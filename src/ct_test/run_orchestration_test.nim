## Tests for the parallel-run + partition orchestration (run_orchestration.nim).
##
## Coverage:
## * parsePartitionFile / parsePartitionArg — comments, blanks, empty allow-list
##   semantics, and the argument errors for a ``file:`` spec with no path or
##   no file, which ``ct-test test run --partition`` reports.
## * enumerateRunUnits — single vs. file scope selection by capability, the
##   unit's owning provider, absolute and missing files, unknown providers.
## * filterByPartition — allow-list inclusion/exclusion + skip counting, for
##   single and file scopes alike.
## * resolveThreadCount / runUnits — the explicit count, ``REPRO_TEST_THREADS``,
##   the CPU-count default, and never more workers than units.
## * Dispatch — canRunScope, isRunnableUnit, and the four refusals a run
##   records before calling a provider; which provider runs a unit; the
##   provider's own diagnostics; the read-set capture's per-unit counts.
## * summarize / summaryToJson — pass/fail/skip aggregation from events, the
##   documented exit statuses, and the counts the verdict messages give.
## * runUnits (integration) — an in-process provider whose ``run`` emits real
##   ``TestEvent`` streams is driven through the worker pool with and without a
##   partition file; exact executed/skipped/passed/failed counts and per-test
##   event kinds are asserted.
## * runEvents / runEventsJsonLines and ``ct-test test run --events`` — the
##   per-test event stream is in a worker-independent order, round-trips
##   through the contracts reader with each test's real status, and is written
##   by the CLI entry point (``runCtTest``) to the path ``--events`` names.
## * runUnits (worker-heap hand-off) — a high-thread-count run is executed in a
##   CHILD PROCESS and its exit status asserted, because the defect this guards
##   is a fatal signal (see "worker-heap hand-off" below), which no in-process
##   assertion can survive.
##
## The integration provider runs entirely in-process (no toolchain needed) so
## the test is self-contained and deterministic; it exercises the exact
## orchestration path real providers use (worker pool → provider.run(scope) →
## event aggregation), differing only in that the events are produced directly
## rather than via execCaptured. It is a fixture, not a mock of a collaborator:
## nothing is stubbed out of ``run_orchestration`` itself — the real queue, the
## real worker threads, the real aggregation and the real summary reduction all
## run. Only the leaf ``TestProvider.run`` is supplied by the test, exactly as a
## real language adapter would supply it, so the orchestration under test is
## exercised end to end without depending on an external toolchain.

import std/[atomics, json, options, os, osproc, sets, strutils, tables, unittest]

import contracts
import discovery
import run_orchestration
import run_read_capture
import ct_test

# ---------------------------------------------------------------------------
# In-process fixture provider
# ---------------------------------------------------------------------------

const
  FixtureProviderId = "fixture-inproc"
  FixtureLanguage = "fixture"
  FixtureFramework = "inproc"

proc fixtureCapabilities(canRunSingle: bool): TestCapabilities =
  TestCapabilities(
    canDiscoverProject: true,
    canDiscoverFile: true,
    canLocateTests: true,
    canRunProject: true,
    canRunFile: true,
    canRunSingle: canRunSingle,
    canRecordProject: false,
    canRecordFile: false,
    canRecordSingle: false,
    canCapturePerTestOutput: true,
    canMapTraceEntryPoints: false,
    emitsStructuredEvents: true)

proc fixtureInfo(canRunSingle: bool): TestProviderInfo =
  TestProviderInfo(
    id: FixtureProviderId,
    language: FixtureLanguage,
    framework: FixtureFramework,
    displayName: "In-process fixture provider",
    version: "test",
    capabilities: fixtureCapabilities(canRunSingle))

proc fixtureItem(name: string; line: int; shouldFail: bool): TestItem =
  ## A discovered item whose *selector* encodes the desired outcome
  ## (``::pass`` / ``::fail``) so the in-process ``run`` proc can decide
  ## deterministically from the scope alone (workers are stateless).
  let relative = "tests/" & name & ".fixture"
  let outcome = if shouldFail: "fail" else: "pass"
  let selector = relative & "::" & name & "::" & outcome
  TestItem(
    id: makeTestItemId(FixtureProviderId, FixtureLanguage, FixtureFramework,
      relative, selector),
    providerId: FixtureProviderId,
    language: FixtureLanguage,
    framework: FixtureFramework,
    name: name,
    kind: tikCase,
    file: relative,
    range: SourceRange(startLine: line, startColumn: 1, endLine: line, endColumn: 10),
    selector: selector,
    parentId: "",
    tags: @["fixture"],
    location: LocationProvenance(
      source: lskPattern, detail: "in-process fixture", confidence: lcHigh),
    stale: false,
    staleReason: "")

proc fixtureRun(scope: TestScope): ProviderResult[seq[TestEvent]] {.gcsafe.} =
  ## Emit a deterministic event stream for one scope: run-started,
  ## test-started, test-finished (status decoded from the selector suffix),
  ## run-finished. This is the shape a real provider's ``run`` would return
  ## after parsing its subprocess output.
  let failed = scope.selector.endsWith("::fail")
  let status = if failed: tsFailed else: tsPassed
  var events: seq[TestEvent] = @[]
  events.add TestEvent(
    schemaVersion: TestEventSchemaVersion, kind: tekRunStarted,
    providerId: FixtureProviderId, runId: scope.testId)
  events.add TestEvent(
    schemaVersion: TestEventSchemaVersion, kind: tekTestStarted,
    providerId: FixtureProviderId, runId: scope.testId, testId: scope.testId)
  events.add TestEvent(
    schemaVersion: TestEventSchemaVersion, kind: tekTestFinished,
    providerId: FixtureProviderId, runId: scope.testId, testId: scope.testId,
    status: some(status), durationMs: 1)
  events.add TestEvent(
    schemaVersion: TestEventSchemaVersion, kind: tekRunFinished,
    providerId: FixtureProviderId, runId: scope.testId)
  ProviderResult[seq[TestEvent]](diagnostics: @[], value: events)

proc newFixtureProvider(canRunSingle: bool): M1Provider =
  var provider = TestProvider(info: fixtureInfo(canRunSingle))
  provider.run = fixtureRun
  M1Provider(provider: provider, relevantConfigFiles: @[])

proc fixtureRegistry(canRunSingle = true): ProviderRegistry =
  ProviderRegistry(providers: @[newFixtureProvider(canRunSingle)])

proc newRefusingProvider(): M1Provider =
  ## A provider that declares it can run NOTHING — the shape ``nim-unittest``,
  ## ``python-pytest``, ``python-unittest`` and every ``smart-*`` harness ship
  ## in today — but whose ``run`` proc would nonetheless report a pass.
  ##
  ## The lie is the instrument: if the orchestrator ever dispatches to it, the
  ## summary shows ``executed == 1`` and ``passed == 1``. Asserting those stay
  ## zero is what proves ``run`` was never invoked, without needing to observe
  ## a side effect from inside a worker thread.
  var info = fixtureInfo(canRunSingle = false)
  info.capabilities.canRunProject = false
  info.capabilities.canRunFile = false
  info.capabilities.canRunSingle = false
  var provider = TestProvider(info: info)
  provider.run = fixtureRun
  M1Provider(provider: provider, relevantConfigFiles: @[])

proc fixtureResponse(items: seq[TestItem]; workspaceRoot = "/tmp/ws"): DiscoverResponse =
  DiscoverResponse(
    schemaVersion: DiscoverSchemaVersion,
    workspaceRoot: workspaceRoot,
    file: "",
    catalogs: @[TestCatalog(
      schemaVersion: TestCatalogSchemaVersion,
      provider: fixtureInfo(true),
      items: items,
      diagnostics: @[])],
    diagnostics: @[])

# ---------------------------------------------------------------------------
# Several providers in one registry
# ---------------------------------------------------------------------------
#
# A real workspace mixes providers in one queue, so a unit's owner is looked
# up, never assumed.

const SecondProviderId = "fixture-second"
  ## A second provider that runs tests, and fails every one it runs.

proc secondRun(scope: TestScope): ProviderResult[seq[TestEvent]] {.gcsafe.} =
  ## One ``test-finished`` that FAILS, whatever the selector says, signed with
  ## this provider's id. If ``fixtureRun`` ran the unit instead, it would
  ## report a pass signed by the first provider, so the summary and the
  ## events both show which provider really ran it.
  ProviderResult[seq[TestEvent]](diagnostics: @[], value: @[TestEvent(
    schemaVersion: TestEventSchemaVersion, kind: tekTestFinished,
    providerId: SecondProviderId, runId: scope.testId, testId: scope.testId,
    status: some(tsFailed), durationMs: 1)])

proc newSecondProvider(): M1Provider =
  var provider = TestProvider(info: fixtureInfo(canRunSingle = true))
  provider.info.id = SecondProviderId
  provider.run = secondRun
  M1Provider(provider: provider, relevantConfigFiles: @[])

# One registry can also hold one owner for each way a dispatch can end: the
# provider runs the unit, or the run refuses it before calling the provider.

const
  RefusingProviderId = "fixture-refusing"
  NoRunProviderId = "fixture-no-run"
  UnregisteredProviderId = "fixture-unregistered"
    ## Named by items, registered by no registry below.

proc withProviderId(provider: M1Provider; id: string): M1Provider =
  ## ``provider`` under another id, so one registry can hold several of the
  ## fixtures above side by side.
  result = provider
  result.provider.info.id = id

proc noRunProvider(): M1Provider =
  ## Declares it can run single tests, but has no ``run`` implementation.
  M1Provider(provider: TestProvider(info: fixtureInfo(canRunSingle = true)),
             relevantConfigFiles: @[])

proc warningRun(scope: TestScope): ProviderResult[seq[TestEvent]] {.gcsafe.} =
  ## ``fixtureRun``, plus a warning from the provider about the unit it ran.
  result = fixtureRun(scope)
  result.diagnostics.add diagnostic(
    dsWarning, "fixture warning for " & scope.testId, scope.file)

proc ownedItem(name, providerId: string; line: int;
               extraTags: seq[string] = @[]): TestItem =
  ## A passing fixture item owned by ``providerId``, with ``extraTags`` added.
  result = fixtureItem(name, line, shouldFail = false)
  result.providerId = providerId
  for tag in extraTags:
    result.tags.add tag

proc outcomeFor(runResult: TestRunResult; testId: string): RunUnitOutcome =
  ## The outcome of the unit for ``testId``. Outcomes come back in completion
  ## order, so they are looked up, never indexed.
  for outcome in runResult.outcomes:
    if outcome.testId == testId:
      return outcome
  raise newException(KeyError, "no outcome for " & testId)

# ---------------------------------------------------------------------------
# Worker-heap hand-off stress (regression guard)
# ---------------------------------------------------------------------------
#
# Nim's ARC/ORC allocator is per-thread and each thread's ``MemRegion`` lives in
# that thread's TLS. A heap block may only be freed while the thread that
# allocated it is still alive — otherwise ``rawDealloc`` follows a dangling
# ``PSmallChunk.owner`` into ``addToSharedFreeList`` and the process dies with
# SIGSEGV. ``runUnits`` used to return worker-allocated results to its caller
# *after* joining the workers, so `ct-test test run` reliably dumped core once
# enough workers had run for glibc to stop caching their retired stacks — and it
# did so only **after** printing a correct-looking summary, so stdout said
# success while `$?` said 139.
#
# On Linux/glibc that boundary is exactly 21 workers: Nim gives every thread its
# own 2 MiB stack (``ThreadStackSize`` in ``std/typedthreads``, independent of
# `ulimit -s`), so glibc's 40 MiB `stack_cache_maxsize` retains exactly 20 of
# them. Fewer workers is NOT safe, only quiet — the same illegal write lands in
# a retired-but-still-mapped region. Running this binary under
# `GLIBC_TUNABLES=glibc.pthread.stack_cache_size=0` removes the cache and makes
# the defect fatal at a single worker; that is the amplifier to reach for when
# stress-testing any threaded Nim code in this repo.
#
# The failure is a fatal signal, so it cannot be observed with ``check``: the
# test binary would die too. The guard therefore re-executes THIS binary in a
# child process and asserts the child's exit status, which is the property the
# CLI contract actually needs ("exit 0 at the default thread count").

const
  StressChildFlag = "--ct-orch-heap-handoff-child"
    ## argv[1] marker that turns this test binary into the stress child.
  StressUnits = 200
    ## Enough units that every worker gets several, and enough total payload
    ## that worker allocations spread across many allocator chunks.
  StressEventsPerUnit = 40
  StressPayloadBytes = 200

proc stressRun(scope: TestScope): ProviderResult[seq[TestEvent]] {.gcsafe.} =
  ## Like ``fixtureRun`` but with a bulky event stream: the regression being
  ## guarded is about *heap ownership*, so each unit must make its worker
  ## allocate a non-trivial amount of string/seq payload that then has to
  ## survive the hand-off back to the spawning thread.
  let failed = scope.selector.endsWith("::fail")
  var events: seq[TestEvent] = @[]
  for i in 0 ..< StressEventsPerUnit:
    events.add TestEvent(
      schemaVersion: TestEventSchemaVersion, kind: tekOutput,
      providerId: FixtureProviderId, runId: scope.testId, testId: scope.testId,
      output: repeat("x", StressPayloadBytes) & $i & scope.selector)
  events.add TestEvent(
    schemaVersion: TestEventSchemaVersion, kind: tekTestFinished,
    providerId: FixtureProviderId, runId: scope.testId, testId: scope.testId,
    status: some(if failed: tsFailed else: tsPassed), durationMs: 1)
  ProviderResult[seq[TestEvent]](diagnostics: @[], value: events)

proc stressRegistry(): ProviderRegistry =
  var provider = TestProvider(info: fixtureInfo(canRunSingle = true))
  provider.run = stressRun
  ProviderRegistry(providers: @[M1Provider(
    provider: provider, relevantConfigFiles: @[])])

proc stressUnits(registry: ProviderRegistry): seq[RunUnit] =
  var items: seq[TestItem] = @[]
  for i in 0 ..< StressUnits:
    items.add fixtureItem("stress" & $i, i + 1, i mod 3 == 0)
  enumerateRunUnits(fixtureResponse(items), registry)

proc stableSummaryJson(summary: TestRunSummary): JsonNode =
  ## The summary minus the two fields that legitimately vary with the worker
  ## count, so a 32-thread run and a 1-thread run can be compared for equality.
  result = summaryToJson(summary)
  result.delete "wall_time_ms"
  result.delete "threads"

const StressSummaryMarker = "STRESS-SUMMARY "

proc runStressChild(threads: int) =
  ## Child-process body: run ``StressUnits`` units across ``threads`` workers,
  ## report the summary, and then explicitly release the whole result — the
  ## release is the operation that used to fault, so forcing it here makes the
  ## failure land inside the child rather than depending on teardown timing.
  var registry = stressRegistry()
  let units = stressUnits(registry)
  var runResult = runUnits(registry, units, emptyPartition(), threads = threads)
  let summary = summarize(runResult)
  echo StressSummaryMarker, $stableSummaryJson(summary)
  echo "STRESS-THREADS ", runResult.threads
  reset(runResult)
  echo "STRESS-RELEASED"

when isMainModule:
  # Must run before any `suite` body executes, so the child does nothing but
  # the stress run. Placed here (rather than at the end of the file) because
  # `suite` blocks execute as the module body is evaluated.
  let childArgs = commandLineParams()
  if childArgs.len == 2 and childArgs[0] == StressChildFlag:
    runStressChild(parseInt(childArgs[1]))
    quit(0)

proc tempPartitionFile(name, content: string): string =
  let path = getTempDir() / ("ct-orch-part-" & name & "-" &
    $getCurrentProcessId() & ".txt")
  writeFile(path, content)
  path

# ---------------------------------------------------------------------------
# Unit tests
# ---------------------------------------------------------------------------

suite "partition file parsing":
  test "ignores blanks and comments, keeps ids":
    let path = tempPartitionFile("basic", """
# a leading comment
fixture-inproc/fixture/inproc/tests/a.fixture::a::pass

  fixture-inproc/fixture/inproc/tests/b.fixture::b::fail   # trailing comment
# another comment

""")
    defer: removeFile(path)
    let spec = parsePartitionFile(path)
    check spec.mode == pmFile
    check spec.allowed.len == 2
    check "fixture-inproc/fixture/inproc/tests/a.fixture::a::pass" in spec.allowed
    check "fixture-inproc/fixture/inproc/tests/b.fixture::b::fail" in spec.allowed

  test "empty file yields an empty allow-list that admits nothing":
    let path = tempPartitionFile("empty", "\n# only a comment\n\n")
    defer: removeFile(path)
    let spec = parsePartitionFile(path)
    check spec.mode == pmFile
    check spec.allowed.len == 0
    check not spec.admits("anything")

  test "emptyPartition admits everything":
    let spec = emptyPartition()
    check spec.mode == pmNone
    check spec.admits("any-id")

  test "parsePartitionArg rejects non-file specs":
    expect ValueError:
      discard parsePartitionArg("slice:1/4")
    expect ValueError:
      discard parsePartitionArg("hash:deadbeef")
    expect ValueError:
      discard parsePartitionArg("file:")

  test "parsePartitionArg reads a file: spec":
    let path = tempPartitionFile("arg", "id-one\nid-two\n")
    defer: removeFile(path)
    let spec = parsePartitionArg("file:" & path)
    check spec.mode == pmFile
    check spec.allowed == toHashSet(@["id-one", "id-two"])

  test "parsePartitionArg names what is wrong with a file: spec":
    ## The CLI prints this message as the run's argument error, so it must say
    ## whether the path is missing or the file is. It must also be a
    ## ``ValueError``: that is the type the CLI turns into the error document.
    try:
      discard parsePartitionArg("file:")
      checkpoint "parsePartitionArg(\"file:\") raised nothing"
      fail()
    except ValueError as err:
      check "requires a path" in err.msg
    let missing = getTempDir() / ("ct-orch-part-missing-" &
                                  $getCurrentProcessId() & ".txt")
    removeFile(missing)
    try:
      discard parsePartitionArg("file:" & missing)
      checkpoint "a missing partition file raised nothing"
      fail()
    except ValueError as err:
      check "not found" in err.msg
      check missing in err.msg

suite "run-unit enumeration":
  test "single-capable provider builds tskSingle scopes":
    let items = @[fixtureItem("a", 2, false), fixtureItem("b", 3, true)]
    let response = fixtureResponse(items)
    let units = enumerateRunUnits(response, fixtureRegistry(canRunSingle = true))
    check units.len == 2
    for i, unit in units:
      check unit.providerId == FixtureProviderId
      check unit.scope.kind == tskSingle
      check unit.scope.testId == items[i].id
      check unit.scope.selector == items[i].selector
      check unit.scope.projectRoot == response.workspaceRoot
      # workspace-relative file is resolved to an absolute path
      check unit.scope.file == response.workspaceRoot / items[i].file

  test "non-single provider falls back to tskFile scopes":
    let items = @[fixtureItem("a", 2, false)]
    let response = fixtureResponse(items)
    let units = enumerateRunUnits(response, fixtureRegistry(canRunSingle = false))
    check units.len == 1
    check units[0].scope.kind == tskFile
    check units[0].scope.testId == ""
    check units[0].scope.selector == ""
    check units[0].scope.file == response.workspaceRoot / items[0].file

  test "enumeration covers items across multiple catalogs":
    var response = fixtureResponse(@[fixtureItem("a", 2, false)])
    response.catalogs.add TestCatalog(
      schemaVersion: TestCatalogSchemaVersion,
      provider: fixtureInfo(true),
      items: @[fixtureItem("b", 3, true), fixtureItem("c", 4, false)],
      diagnostics: @[])
    let units = enumerateRunUnits(response, fixtureRegistry())
    check units.len == 3

  test "an absolute file is kept, a missing one stays missing, in either scope":
    ## Only a workspace-relative file is resolved against the workspace root.
    ## A path that is already absolute is used as given, and an item with no
    ## file is not handed the workspace root as if it were one. A file scope
    ## carries the project root just as a single-test scope does.
    let elsewhere = getTempDir() / "ct-orch-elsewhere" / "abs.fixture"
    check isAbsolute(elsewhere)
    var absolute = fixtureItem("abs", 2, false)
    absolute.file = elsewhere
    var fileless = fixtureItem("nofile", 3, false)
    fileless.file = ""
    let response = fixtureResponse(@[absolute, fileless])
    for canRunSingle in [true, false]:
      checkpoint "canRunSingle = " & $canRunSingle
      let units = enumerateRunUnits(response, fixtureRegistry(canRunSingle))
      check units.len == 2
      if units.len == 2:
        check units[0].scope.file == elsewhere
        check units[1].scope.file == ""
        for unit in units:
          check unit.scope.projectRoot == response.workspaceRoot

  test "a unit belongs to the provider its item names, else to its catalog's":
    ## Units from several providers share one queue, so the owner travels
    ## with the item. An item that names no owner belongs to the provider
    ## whose catalog listed it.
    var named = fixtureItem("named", 2, false)
    named.providerId = SecondProviderId
    var unnamed = fixtureItem("unnamed", 3, false)
    unnamed.providerId = ""
    let registry = ProviderRegistry(providers: @[
      newFixtureProvider(canRunSingle = true), newSecondProvider()])
    let units = enumerateRunUnits(fixtureResponse(@[named, unnamed]), registry)
    check units.len == 2
    if units.len == 2:
      check units[0].providerId == SecondProviderId
      check units[1].providerId == FixtureProviderId

  test "a provider the registry does not know gets a file scope":
    ## Nothing is known about what an unregistered provider can run, so no
    ## single-test scope is assumed for it.
    let units = enumerateRunUnits(fixtureResponse(@[fixtureItem("a", 2, false)]),
                                  ProviderRegistry(providers: @[]))
    check units.len == 1
    if units.len == 1:
      check units[0].providerId == FixtureProviderId
      check units[0].scope.kind == tskFile
      check units[0].scope.testId == ""

suite "partition filtering":
  test "selects admitted units and counts the rest as skipped":
    let items = @[
      fixtureItem("a", 2, false),
      fixtureItem("b", 3, true),
      fixtureItem("c", 4, false)]
    let response = fixtureResponse(items)
    let units = enumerateRunUnits(response, fixtureRegistry())
    var allowed = initHashSet[string]()
    allowed.incl items[0].id
    allowed.incl items[2].id
    let spec = PartitionSpec(mode: pmFile, allowed: allowed)
    let (selected, skipped) = filterByPartition(units, spec)
    check selected.len == 2
    check skipped == 1
    check selected[0].item.id == items[0].id
    check selected[1].item.id == items[2].id

  test "no partition selects everything":
    let items = @[fixtureItem("a", 2, false), fixtureItem("b", 3, true)]
    let units = enumerateRunUnits(fixtureResponse(items), fixtureRegistry())
    let (selected, skipped) = filterByPartition(units, emptyPartition())
    check selected.len == 2
    check skipped == 0

  test "file-scoped units are matched by their test id":
    ## A provider that cannot run single tests gets file scopes, which carry
    ## no test id. The allow-list still lists test ids, so the filter has to
    ## match them against the unit's item.
    let items = @[fixtureItem("a", 2, false), fixtureItem("b", 3, true)]
    let units = enumerateRunUnits(fixtureResponse(items),
                                  fixtureRegistry(canRunSingle = false))
    check units.len == 2
    check units[0].scope.kind == tskFile
    let (selected, skipped) = filterByPartition(units,
      PartitionSpec(mode: pmFile, allowed: toHashSet(@[items[1].id])))
    check skipped == 1
    check selected.len == 1
    if selected.len == 1:
      check selected[0].item.id == items[1].id

# ---------------------------------------------------------------------------
# Worker thread count
# ---------------------------------------------------------------------------

const ThreadsEnvVar = "REPRO_TEST_THREADS"
  ## Written out rather than read from ``ReproTestThreadsEnv``. The name is the
  ## interface the design doc gives and other runners set, so if the constant
  ## changes, these tests must fail rather than follow it.

template withThreadsEnv(value: string; body: untyped) =
  ## Run ``body`` with ``REPRO_TEST_THREADS`` set to ``value``, or unset when
  ## ``value`` is empty, then restore whatever this process had before.
  let hadThreadsEnv = existsEnv(ThreadsEnvVar)
  let savedThreadsEnv = getEnv(ThreadsEnvVar)
  if value.len == 0:
    delEnv(ThreadsEnvVar)
  else:
    putEnv(ThreadsEnvVar, value)
  try:
    body
  finally:
    if hadThreadsEnv:
      putEnv(ThreadsEnvVar, savedThreadsEnv)
    else:
      delEnv(ThreadsEnvVar)

suite "worker thread count":
  test "an explicit thread count wins over REPRO_TEST_THREADS":
    withThreadsEnv("7"):
      check resolveThreadCount(3) == 3
      check resolveThreadCount(1) == 1

  test "with no explicit count, REPRO_TEST_THREADS decides, spaces trimmed":
    for (value, expected) in [("1", 1), ("7", 7), ("12", 12),
                              (" 5\n", 5), ("\t11 ", 11)]:
      withThreadsEnv(value):
        checkpoint "REPRO_TEST_THREADS=" & escape(value)
        check resolveThreadCount(0) == expected

  test "REPRO_TEST_THREADS below one still gives one thread":
    for value in ["0", "-3"]:
      withThreadsEnv(value):
        checkpoint "REPRO_TEST_THREADS=" & value
        check resolveThreadCount(0) == 1

  test "unset or not a number, the default is the CPU count":
    let cpus = max(1, osproc.countProcessors())
    for value in ["", "lots", "4x"]:
      withThreadsEnv(value):
        checkpoint "REPRO_TEST_THREADS=" & escape(value)
        check resolveThreadCount(0) == cpus

  test "runUnits takes its default thread count from REPRO_TEST_THREADS":
    var registry = fixtureRegistry()
    let units = enumerateRunUnits(fixtureResponse(@[
      fixtureItem("a", 1, false), fixtureItem("b", 2, false),
      fixtureItem("c", 3, false)]), registry)
    withThreadsEnv("2"):
      let runResult = runUnits(registry, units)
      check runResult.threads == 2
      check summarize(runResult).executed == 3

  test "never more workers than units":
    ## ``threads`` reports the workers actually used, and a run never starts
    ## more of them than it has units to hand out.
    var registry = fixtureRegistry()
    let units = enumerateRunUnits(fixtureResponse(@[
      fixtureItem("a", 1, false), fixtureItem("b", 2, true)]), registry)
    let runResult = runUnits(registry, units, threads = 8)
    check runResult.threads == 2
    let summary = summarize(runResult)
    check summary.threads == 2
    check summary.executed == 2
    check summaryToJson(summary)["threads"].getInt == 2

proc finishedEvent(status: TestResultStatus): TestEvent =
  TestEvent(
    schemaVersion: TestEventSchemaVersion, kind: tekTestFinished,
    providerId: FixtureProviderId, runId: "r", testId: "t",
    status: some(status))

proc statusEvent(kind: TestEventKind; status: TestResultStatus): TestEvent =
  ## An event other than ``test-finished`` that still carries a status, as
  ## real providers' ``failure``, ``run-finished`` and ``record-finished``
  ## events do.
  TestEvent(
    schemaVersion: TestEventSchemaVersion, kind: kind,
    providerId: FixtureProviderId, runId: "r", testId: "t",
    status: some(status), message: $status)

suite "summary aggregation":
  test "executed counts finished TESTS, not dispatched units":
    ## The defect this pins: ``executed`` used to be ``dispatchedUnits``, so a
    ## run that handed out four units and finished three tests reported four
    ## — and a run that handed out 333 and finished none reported 333.
    let runResult = TestRunResult(
      totalDiscovered: 5,
      skippedByPartition: 1,
      dispatchedUnits: 4,
      threads: 2,
      wallTimeMs: 7,
      outcomes: @[
        RunUnitOutcome(events: @[finishedEvent(tsPassed)]),
        RunUnitOutcome(events: @[finishedEvent(tsPassed)]),
        RunUnitOutcome(events: @[finishedEvent(tsFailed)]),
        RunUnitOutcome(events: @[finishedEvent(tsSkipped)])])
    let summary = summarize(runResult)
    check summary.totalDiscovered == 5
    check summary.dispatchedUnits == 4
    check summary.executed == 3
    check summary.skipped == 1
    check summary.skippedByPartition == 1
    check summary.passed == 2
    check summary.failed == 1
    check summary.threads == 2
    check summary.wallTimeMs == 7
    # The invariant every reader already assumed, now actually true.
    check summary.passed + summary.failed == summary.executed
    check summary.runVerdict == rvFailed
    check runExitCode(summary) == ExitTestsFailed

  test "errored status counts as failed and as executed":
    let runResult = TestRunResult(
      totalDiscovered: 1, dispatchedUnits: 1, threads: 1,
      outcomes: @[RunUnitOutcome(events: @[finishedEvent(tsErrored)])])
    let summary = summarize(runResult)
    check summary.failed == 1
    check summary.executed == 1
    check summary.runVerdict == rvFailed
    check runExitCode(summary) == 1

  test "a run that dispatched units but finished no test does not pass":
    ## The reported defect, at the reduction that produced it: 333 units
    ## dispatched, zero tests finished, exit 0.
    let runResult = TestRunResult(
      totalDiscovered: 333, dispatchedUnits: 333, threads: 4,
      outcomes: @[RunUnitOutcome(events: @[])])
    let summary = summarize(runResult)
    check summary.executed == 0
    check summary.passed == 0
    check summary.failed == 0
    check summary.runVerdict == rvNothingExecuted
    check runExitCode(summary) == ExitNothingExecuted
    check runExitCode(summary) != 0
    # And it says why, in both halves.
    let report = runVerdictReport(summary)
    check "no test executed" in report.message
    check "333" in report.message
    check report.remedy.len > 0

  test "an all-skipped run is nothing-executed, and the message says so":
    ## Same verdict as "nothing ran at all" — a skip runs no assertion, so it
    ## is not evidence — but a different message, because the two need
    ## different remedies. This mirrors ``certificate_issuance``'s single
    ## ``wrNoTestsExecuted`` reason with its two wordings.
    let runResult = TestRunResult(
      totalDiscovered: 2, dispatchedUnits: 2, threads: 1,
      outcomes: @[
        RunUnitOutcome(events: @[finishedEvent(tsSkipped)]),
        RunUnitOutcome(events: @[finishedEvent(tsSkipped)])])
    let summary = summarize(runResult)
    check summary.skipped == 2
    check summary.executed == 0
    check summary.runVerdict == rvNothingExecuted
    check runExitCode(summary) == ExitNothingExecuted
    let report = runVerdictReport(summary)
    check "skipped" in report.message
    check "2" in report.message
    check "un-skip" in report.remedy

  test "an empty dispatch names the partition allow-list":
    let summary = summarize(TestRunResult(
      totalDiscovered: 5, skippedByPartition: 5, dispatchedUnits: 0,
      threads: 1, outcomes: @[]))
    check summary.runVerdict == rvNothingExecuted
    check runExitCode(summary) == ExitNothingExecuted
    let report = runVerdictReport(summary)
    check "no unit was dispatched" in report.message
    check "allow-list" in report.remedy

  test "an entirely unrunnable dispatch says which capability refused":
    let runResult = TestRunResult(
      totalDiscovered: 2, dispatchedUnits: 2, threads: 1,
      outcomes: @[
        RunUnitOutcome(providerId: "nim-unittest", unrunnable: true),
        RunUnitOutcome(providerId: "nim-unittest", unrunnable: true)])
    let summary = summarize(runResult)
    check summary.unrunnableUnits == 2
    check summary.runVerdict == rvNothingExecuted
    check runExitCode(summary) == ExitNothingExecuted
    let report = runVerdictReport(summary)
    check "cannot run them" in report.message
    check "unrunnable" in report.remedy
    # No standalone warning: the verdict already covers it.
    check unrunnableNotice(summary) == ""
    check unrunnableByProvider(runResult) == @[(providerId: "nim-unittest", units: 2)]

  test "a partly unrunnable run still passes, but warns unmissably":
    ## Deliberate boundary. Partial coverage is normal and a unit no provider
    ## can run is one the runner could not ASK about — it narrows the answer's
    ## scope rather than falsifying it. Reddening here would fail a great many
    ## runs that legitimately pass. A run that could ask about NOTHING is the
    ## case that reddens, and it is covered above.
    let runResult = TestRunResult(
      totalDiscovered: 3, dispatchedUnits: 3, threads: 1,
      outcomes: @[
        RunUnitOutcome(providerId: "fixture", events: @[finishedEvent(tsPassed)]),
        RunUnitOutcome(providerId: "nim-unittest", unrunnable: true),
        RunUnitOutcome(providerId: "python-pytest", unrunnable: true)])
    let summary = summarize(runResult)
    check summary.executed == 1
    check summary.unrunnableUnits == 2
    check summary.runVerdict == rvPassed
    check runExitCode(summary) == 0
    check runVerdictReport(summary).message == ""
    let notice = unrunnableNotice(summary)
    check "2 of 3" in notice
    check "never attempted" in notice
    # Sorted, aggregated per provider — not one line per unit.
    check unrunnableByProvider(runResult) == @[
      (providerId: "nim-unittest", units: 1),
      (providerId: "python-pytest", units: 1)]

  test "a run that executed and passed still exits 0":
    let summary = summarize(TestRunResult(
      totalDiscovered: 2, dispatchedUnits: 2, threads: 1,
      outcomes: @[
        RunUnitOutcome(events: @[finishedEvent(tsPassed)]),
        RunUnitOutcome(events: @[finishedEvent(tsPassed)])]))
    check summary.executed == 2
    check summary.runVerdict == rvPassed
    check runExitCode(summary) == ExitRunPassed
    check runVerdictReport(summary).message == ""
    check unrunnableNotice(summary) == ""

  test "a failing run outranks a mostly-skipped one":
    ## Order in ``runVerdict`` is load-bearing: ``failed > 0`` wins outright so
    ## the failing case keeps its exit status regardless of what else the run
    ## did or did not manage.
    let summary = summarize(TestRunResult(
      totalDiscovered: 3, dispatchedUnits: 3, threads: 1,
      outcomes: @[
        RunUnitOutcome(events: @[finishedEvent(tsFailed)]),
        RunUnitOutcome(events: @[finishedEvent(tsSkipped)]),
        RunUnitOutcome(providerId: "nim-unittest", unrunnable: true)]))
    check summary.runVerdict == rvFailed
    check runExitCode(summary) == ExitTestsFailed

  test "summaryToJson uses the cross-runner schema keys":
    let summary = TestRunSummary(
      totalDiscovered: 3, dispatchedUnits: 2, executed: 2,
      skipped: 0, skippedByPartition: 1, passed: 1, failed: 1,
      unrunnableUnits: 0, wallTimeMs: 9, threads: 4)
    let node = summaryToJson(summary)
    check node["total"].getInt == 3
    check node["dispatched"].getInt == 2
    check node["executed"].getInt == 2
    check node["skipped"].getInt == 0
    check node["skipped_by_partition"].getInt == 1
    check node["passed"].getInt == 1
    check node["failed"].getInt == 1
    check node["unrunnable"].getInt == 0
    check node["wall_time_ms"].getInt == 9
    check node["threads"].getInt == 4
    check node["verdict"].getStr == "failed"

  test "the JSON verdict always agrees with the process exit status":
    ## The two must never diverge: a consumer that reads the field and a
    ## consumer that reads `$?` have to reach the same conclusion.
    for summary in [
        TestRunSummary(executed: 1, passed: 1),
        TestRunSummary(executed: 1, failed: 1),
        TestRunSummary(dispatchedUnits: 3),
        TestRunSummary(dispatchedUnits: 3, skipped: 3)]:
      let verdict = summaryToJson(summary)["verdict"].getStr
      case runExitCode(summary)
      of ExitRunPassed: check verdict == "passed"
      of ExitTestsFailed: check verdict == "failed"
      of ExitNothingExecuted: check verdict == "nothing-executed"
      else: check false

  test "the exit statuses are the documented 0, 1 and 2":
    ## CI lanes and the desktop host compare ``$?`` with these numbers, so
    ## they are written out here rather than read from the constants under
    ## test (the design doc's exit table).
    check runExitCode(TestRunSummary(executed: 1, passed: 1)) == 0
    check runExitCode(TestRunSummary(executed: 1, failed: 1)) == 1
    check runExitCode(TestRunSummary(dispatchedUnits: 3)) == 2
    check runExitCode(TestRunSummary(dispatchedUnits: 3, skipped: 3)) == 2

  test "only test-finished counts; other events carrying a status are not results":
    ## Real providers put a status on more than ``test-finished``. A failing
    ## example also gets a ``failure`` event, the run closes with a
    ## ``run-finished`` that carries the run's status, and a recording closes
    ## with a ``record-finished`` that carries its own. The Ruby provider emits
    ## all three. Counting any of them would count one test twice.
    let summary = summarize(TestRunResult(
      totalDiscovered: 2, dispatchedUnits: 2, threads: 1,
      outcomes: @[
        RunUnitOutcome(events: @[
          statusEvent(tekFailure, tsFailed),
          finishedEvent(tsFailed),
          statusEvent(tekRunFinished, tsFailed)]),
        RunUnitOutcome(events: @[
          finishedEvent(tsPassed),
          statusEvent(tekRecordFinished, tsPassed),
          statusEvent(tekRunFinished, tsPassed)])]))
    check summary.executed == 2
    check summary.passed == 1
    check summary.failed == 1
    check summary.skipped == 0

  test "a test-finished with no status is not counted, and the rest still are":
    ## The contracts reject such an event (``validateEvent``). If a provider
    ## emits one anyway, it is not a result, and it must not stop the
    ## summary from counting the results that are there.
    let summary = summarize(TestRunResult(
      totalDiscovered: 2, dispatchedUnits: 2, threads: 1,
      outcomes: @[
        RunUnitOutcome(events: @[TestEvent(
          schemaVersion: TestEventSchemaVersion, kind: tekTestFinished,
          providerId: FixtureProviderId, runId: "r", testId: "t",
          status: none(TestResultStatus))]),
        RunUnitOutcome(events: @[finishedEvent(tsPassed)])]))
    check summary.executed == 1
    check summary.passed == 1
    check summary.failed == 0
    check summary.skipped == 0
    check summary.runVerdict == rvPassed

  test "summaryToJson reports the unrunnable count":
    let node = summaryToJson(TestRunSummary(
      totalDiscovered: 3, dispatchedUnits: 3, executed: 1, passed: 1,
      unrunnableUnits: 2, threads: 1))
    check node["unrunnable"].getInt == 2
    check node["verdict"].getStr == "passed"

  test "a failing run's message counts the failures out of the executed tests":
    let summary = summarize(TestRunResult(
      totalDiscovered: 3, dispatchedUnits: 3, threads: 1,
      outcomes: @[
        RunUnitOutcome(events: @[finishedEvent(tsFailed)]),
        RunUnitOutcome(events: @[finishedEvent(tsPassed)]),
        RunUnitOutcome(events: @[finishedEvent(tsPassed)])]))
    check summary.runVerdict == rvFailed
    check "1 of 3 executed tests did not pass" in runVerdictReport(summary).message

  test "the all-skipped message counts the skipped tests, even just one":
    let one = summarize(TestRunResult(
      totalDiscovered: 1, dispatchedUnits: 1, threads: 1,
      outcomes: @[RunUnitOutcome(events: @[finishedEvent(tsSkipped)])]))
    check one.runVerdict == rvNothingExecuted
    check "all 1 that finished were skipped" in runVerdictReport(one).message
    # Three units were dispatched, two finished skipped and one finished
    # nothing. The message counts the skipped tests, not the units.
    let two = summarize(TestRunResult(
      totalDiscovered: 3, dispatchedUnits: 3, threads: 1,
      outcomes: @[
        RunUnitOutcome(events: @[finishedEvent(tsSkipped)]),
        RunUnitOutcome(events: @[finishedEvent(tsSkipped)]),
        RunUnitOutcome(events: @[])]))
    check two.runVerdict == rvNothingExecuted
    check "all 2 that finished were skipped" in runVerdictReport(two).message

  test "the no-finished-test message counts dispatched units, not discovered ones":
    ## Four of the ten discovered tests were filtered out by the partition. The
    ## six that were dispatched are the ones a provider failed to report.
    let summary = summarize(TestRunResult(
      totalDiscovered: 10, skippedByPartition: 4, dispatchedUnits: 6,
      threads: 2, outcomes: newSeq[RunUnitOutcome](6)))
    check summary.runVerdict == rvNothingExecuted
    check "6 units were dispatched" in runVerdictReport(summary).message

  test "a dispatch that was only partly refused is not reported as entirely refused":
    ## One unit of three was refused. The other two reached a provider and
    ## finished nothing. Saying every unit was refused would send the operator
    ## to the providers' capabilities, not to the two that ran and said nothing.
    let summary = summarize(TestRunResult(
      totalDiscovered: 3, dispatchedUnits: 3, threads: 1,
      outcomes: @[
        RunUnitOutcome(providerId: "nim-unittest", unrunnable: true),
        RunUnitOutcome(events: @[]),
        RunUnitOutcome(events: @[])]))
    check summary.unrunnableUnits == 1
    check summary.runVerdict == rvNothingExecuted
    let report = runVerdictReport(summary)
    check "no provider reported a finished test" in report.message
    check "cannot run them" notin report.message

  test "the partial-coverage notice counts the executed tests":
    for (executed, phrase) in [
        (1, "This run's 1 executed test covers only the rest."),
        (2, "This run's 2 executed tests cover only the rest.")]:
      checkpoint "executed = " & $executed
      var outcomes = @[RunUnitOutcome(providerId: "nim-unittest",
                                      unrunnable: true)]
      for _ in 1 .. executed:
        outcomes.add RunUnitOutcome(events: @[finishedEvent(tsPassed)])
      let summary = summarize(TestRunResult(
        totalDiscovered: outcomes.len, dispatchedUnits: outcomes.len,
        threads: 1, outcomes: outcomes))
      check summary.runVerdict == rvPassed
      check phrase in unrunnableNotice(summary)

# ---------------------------------------------------------------------------
# Integration: full worker-pool run via an in-process provider
# ---------------------------------------------------------------------------

suite "parallel run integration":
  setup:
    # Three passing tests, two failing — fixed across the suite so the exact
    # counts below are stable regardless of worker count.
    let items = @[
      fixtureItem("alpha", 2, false),
      fixtureItem("beta", 3, true),
      fixtureItem("gamma", 4, false),
      fixtureItem("delta", 5, true),
      fixtureItem("epsilon", 6, false)]
    let response = fixtureResponse(items)
    var registry = fixtureRegistry(canRunSingle = true)
    let units = enumerateRunUnits(response, registry)

  test "runs every unit with no partition (deterministic counts)":
    # Fixed thread count for determinism per the design's worker-pool note.
    let runResult = runUnits(registry, units, emptyPartition(), threads = 3)
    check runResult.totalDiscovered == 5
    check runResult.dispatchedUnits == 5
    check runResult.skippedByPartition == 0
    check runResult.outcomes.len == 5
    # Each unit produced the full four-event lifecycle.
    for outcome in runResult.outcomes:
      check outcome.events.len == 4
      check outcome.events[0].kind == tekRunStarted
      check outcome.events[1].kind == tekTestStarted
      check outcome.events[2].kind == tekTestFinished
      check outcome.events[3].kind == tekRunFinished
    let summary = summarize(runResult)
    check summary.passed == 3
    check summary.failed == 2
    check summary.executed == 5
    check summary.skippedByPartition == 0
    check runExitCode(summary) == 1

  test "single-threaded run yields identical counts":
    let runResult = runUnits(registry, units, emptyPartition(), threads = 1)
    let summary = summarize(runResult)
    check runResult.threads == 1
    check summary.passed == 3
    check summary.failed == 2
    check summary.executed == 5

  test "partition file restricts the executed set":
    # Allow only the two passing tests alpha + gamma; everything else is
    # skipped_by_partition and must not run.
    let path = tempPartitionFile("integration",
      items[0].id & "\n" & items[2].id & "\n")
    defer: removeFile(path)
    let spec = parsePartitionFile(path)
    let runResult = runUnits(registry, units, spec, threads = 2)
    check runResult.totalDiscovered == 5
    check runResult.dispatchedUnits == 2
    check runResult.skippedByPartition == 3
    check runResult.outcomes.len == 2
    var executedIds = initHashSet[string]()
    for outcome in runResult.outcomes:
      executedIds.incl outcome.testId
    check executedIds == toHashSet(@[items[0].id, items[2].id])
    let summary = summarize(runResult)
    check summary.passed == 2
    check summary.failed == 0
    check summary.executed == 2
    check summary.skippedByPartition == 3
    check runExitCode(summary) == 0

  test "high worker counts return safely and match a single-threaded run":
    # Regression guard for the worker-heap hand-off (see the block comment
    # above ``StressChildFlag``). Pre-fix this child exits 139 with
    # `SIGSEGV … addToSharedFreeList`; the summary it printed first was already
    # correct, which is precisely why the exit status has to be asserted.
    #
    # 32 workers is above the 21-worker Linux/glibc threshold at which retired
    # worker stacks (and the thread-local ``MemRegion``s inside them) stop being
    # cached and start being unmapped, with enough headroom that the guard does
    # not depend on the cache size to the byte. `countProcessors()` is folded in
    # so it also covers "the default thread count on this machine", which is
    # what the CLI uses when `--threads` is omitted.
    #
    # ``StressUnits`` must stay comfortably above this too: ``runUnits`` starts
    # ``min(threads, units)`` workers, so a small unit count would silently cap
    # the pool below the threshold and neuter the guard.
    let threads = max(32, osproc.countProcessors())
    let child = execCmdEx(
      quoteShellCommand([getAppFilename(), StressChildFlag, $threads]))
    checkpoint "child output:\n" & child.output
    check child.exitCode == 0
    check "STRESS-RELEASED" in child.output

    # The parallel result must equal the serial one. A single-threaded run
    # never leaves the calling thread, so it is the trustworthy reference.
    var stressReg = stressRegistry()
    let stressUnitList = stressUnits(stressReg)
    let serial = summarize(
      runUnits(stressReg, stressUnitList, emptyPartition(), threads = 1))

    var childSummary = newJNull()
    var childThreads = 0
    for line in child.output.splitLines():
      if line.startsWith(StressSummaryMarker):
        childSummary = parseJson(line[StressSummaryMarker.len .. ^1])
      elif line.startsWith("STRESS-THREADS "):
        childThreads = parseInt(line["STRESS-THREADS ".len .. ^1].strip())
    check childSummary == stableSummaryJson(serial)
    check childSummary["executed"].getInt == StressUnits
    # The run must actually have been concurrent, or it proves nothing.
    check childThreads == threads

  test "a provider that declares it cannot run is never dispatched to":
    ## The upstream half of the defect. Every shipped Nim/Python/smart-contract
    ## provider declares ``canRun* = false`` and wires ``run`` to a stub that
    ## returns a *warning* and an empty event stream — so "no provider can run
    ## this" and "the provider ran and found nothing" were the same observation
    ## downstream, and neither reached the summary at all.
    var refusing = ProviderRegistry(providers: @[newRefusingProvider()])
    let refusedUnits = enumerateRunUnits(response, refusing)
    check refusedUnits.len == 5
    # No ``canRunSingle`` ⇒ file scope, which this provider also refuses.
    check refusedUnits[0].scope.kind == tskFile

    let runResult = runUnits(refusing, refusedUnits, emptyPartition(), threads = 2)
    check runResult.dispatchedUnits == 5
    check runResult.outcomes.len == 5
    for outcome in runResult.outcomes:
      check outcome.unrunnable
      check outcome.events.len == 0
      # An ERROR, not the warning the stub used to return: a discovered test
      # nothing can run is a fact the run must state, not a footnote.
      check outcome.diagnostics.len == 1
      check outcome.diagnostics[0].severity == dsError
      check "cannot run a file scope" in outcome.diagnostics[0].message

    let summary = summarize(runResult)
    # If ``run`` had been invoked these would be 5 and 3 — see the fixture.
    check summary.executed == 0
    check summary.passed == 0
    check summary.failed == 0
    check summary.unrunnableUnits == 5
    check summary.runVerdict == rvNothingExecuted
    check runExitCode(summary) == ExitNothingExecuted

  test "empty partition skips everything, runs nothing, and does NOT pass":
    ## **Behaviour change, and the one that matters most in CI.** An allow-list
    ## that matches nothing used to exit 0 — so a mis-generated shard reported
    ## a clean run of the tests it never had. It is now
    ## ``ExitNothingExecuted``, with a message that names the allow-list.
    let path = tempPartitionFile("none", "# no ids here\n")
    defer: removeFile(path)
    let spec = parsePartitionFile(path)
    let runResult = runUnits(registry, units, spec, threads = 2)
    check runResult.dispatchedUnits == 0
    check runResult.skippedByPartition == 5
    check runResult.outcomes.len == 0
    let summary = summarize(runResult)
    check summary.passed == 0
    check summary.failed == 0
    check summary.executed == 0
    check summary.runVerdict == rvNothingExecuted
    check runExitCode(summary) == ExitNothingExecuted
    check "allow-list" in runVerdictReport(summary).remedy

# ---------------------------------------------------------------------------
# Dispatch: which provider runs a unit, and the four refusals
# ---------------------------------------------------------------------------

suite "dispatch refusals and per-unit results":
  setup:
    # One registry, and one unit for each way a dispatch can end: it runs; it
    # is refused because the item is tagged not-runnable; because the
    # provider's declared capabilities exclude its scope; because the provider
    # has no ``run`` proc; because no registered provider has its id.
    var registry = ProviderRegistry(providers: @[
      newFixtureProvider(canRunSingle = true),
      newRefusingProvider().withProviderId(RefusingProviderId),
      noRunProvider().withProviderId(NoRunProviderId)])
    let runs = ownedItem("runs", FixtureProviderId, 1)
    let tagged = ownedItem("tagged", FixtureProviderId, 2, @[NotRunnableTag])
    let refused = ownedItem("refused", RefusingProviderId, 3)
    let noRun = ownedItem("norun", NoRunProviderId, 4)
    let unregistered = ownedItem("unregistered", UnregisteredProviderId, 5)
    let units = enumerateRunUnits(
      fixtureResponse(@[runs, tagged, refused, noRun, unregistered]), registry)

  test "canRunScope reads the capability for the scope's own kind":
    let onlyProject = TestCapabilities(canRunProject: true)
    let onlyFile = TestCapabilities(canRunFile: true)
    let onlySingle = TestCapabilities(canRunSingle: true)
    check onlyProject.canRunScope(tskProject)
    check not onlyProject.canRunScope(tskFile)
    check not onlyProject.canRunScope(tskSingle)
    check not onlyFile.canRunScope(tskProject)
    check onlyFile.canRunScope(tskFile)
    check not onlyFile.canRunScope(tskSingle)
    check not onlySingle.canRunScope(tskProject)
    check not onlySingle.canRunScope(tskFile)
    check onlySingle.canRunScope(tskSingle)

  test "isRunnableUnit predicts every refusal the dispatch makes, and no other":
    ## ``isRunnableUnit`` asks ahead of time the same four questions the
    ## dispatch asks before it calls a provider. ``ct test verify`` uses it to
    ## decide which targets a requirement may demand, so it has to agree with
    ## what the run then does, unit by unit.
    check units.len == 5
    let runResult = runUnits(registry, units, threads = 1)
    check runResult.outcomes.len == 5
    var runnable: seq[string] = @[]
    for unit in units:
      checkpoint unit.item.name
      let predicted = isRunnableUnit(registry, unit)
      check predicted == not outcomeFor(runResult, unit.item.id).unrunnable
      if predicted:
        runnable.add unit.item.name
    check runnable == @["runs"]

  test "each refusal is an error that names its cause, and the unit runs nothing":
    let runResult = runUnits(registry, units, threads = 2)
    for (item, cause) in [(tagged, NotRunnableTag),
                          (refused, "cannot run a"),
                          (noRun, "no run implementation"),
                          (unregistered, "no registered provider")]:
      checkpoint item.name
      let outcome = outcomeFor(runResult, item.id)
      check outcome.unrunnable
      check outcome.events.len == 0
      check outcome.diagnostics.len == 1
      if outcome.diagnostics.len == 1:
        check outcome.diagnostics[0].severity == dsError
        check cause in outcome.diagnostics[0].message
    let summary = summarize(runResult)
    check summary.executed == 1
    check summary.passed == 1
    check summary.unrunnableUnits == 4
    check summary.runVerdict == rvPassed
    check unrunnableByProvider(runResult) == @[
      (providerId: FixtureProviderId, units: 1),
      (providerId: NoRunProviderId, units: 1),
      (providerId: RefusingProviderId, units: 1),
      (providerId: UnregisteredProviderId, units: 1)]

  test "a unit is run by the provider that owns it, not the first one registered":
    var twoProviders = ProviderRegistry(providers: @[
      newFixtureProvider(canRunSingle = true), newSecondProvider()])
    let first = ownedItem("first", FixtureProviderId, 1)
    let second = ownedItem("second", SecondProviderId, 2)
    let runResult = runUnits(twoProviders,
      enumerateRunUnits(fixtureResponse(@[first, second]), twoProviders),
      threads = 2)
    check runResult.outcomes.len == 2
    for outcome in runResult.outcomes:
      checkpoint outcome.testId
      check not outcome.unrunnable
      for event in outcome.events:
        check event.providerId == outcome.providerId
    # ``first`` passes under its own provider. ``second``'s provider fails
    # every test it runs, so a pass for it would mean the wrong provider ran it.
    let summary = summarize(runResult)
    check summary.passed == 1
    check summary.failed == 1

  test "a provider's own diagnostics reach its unit's outcome":
    ## Per-unit diagnostics live in the unit's outcome, with the refusals above.
    ## That holds for a provider that ran, too: a library caller of ``runUnits``
    ## finds the provider's warnings there.
    var provider = TestProvider(info: fixtureInfo(canRunSingle = true))
    provider.run = warningRun
    var warning = ProviderRegistry(providers: @[M1Provider(
      provider: provider, relevantConfigFiles: @[])])
    let item = fixtureItem("warns", 1, false)
    let runResult = runUnits(warning,
      enumerateRunUnits(fixtureResponse(@[item]), warning), threads = 1)
    check runResult.outcomes.len == 1
    let outcome = outcomeFor(runResult, item.id)
    check not outcome.unrunnable
    check outcome.events.len == 4
    check outcome.diagnostics.len == 1
    if outcome.diagnostics.len == 1:
      check outcome.diagnostics[0].severity == dsWarning
      check outcome.diagnostics[0].message == "fixture warning for " & item.id

  test "a read-set capture counts every unit whose provider ran, and no refused one":
    ## ``run_read_capture``: a unit whose provider launched nothing through
    ## the shared launcher is counted unmonitored. That makes the read set
    ## "not captured" rather than a false "read nothing". A refused unit ran
    ## nothing and read nothing, so it is not counted. The in-process fixture
    ## launches no process, so the monitor saw none of the units it ran.
    let more = enumerateRunUnits(fixtureResponse(@[
      ownedItem("runs2", FixtureProviderId, 6),
      ownedItem("runs3", FixtureProviderId, 7)]), registry)
    var session: ReadCaptureSession
    let runResult = runUnits(registry, units & more, threads = 2,
                             capture = addr session)
    check summarize(runResult).executed == 3
    check session.unitsUnmonitored.load == 3
    check session.unitsMonitored.load == 0
    check session.launches.load == 0

# ---------------------------------------------------------------------------
# `--events`: the per-test outcomes, for a consumer that renders them
# ---------------------------------------------------------------------------
#
# `ct-test test run` used to print only the aggregate summary, so a consumer
# that shows WHICH test passed and which failed — the desktop Test Results
# pane, which runs the suite through `ct test run` — had nothing to read.
# `--events <path>` writes every `TestEvent` the run produced as JSON Lines, by
# the contracts serialiser, in an order that does not depend on which worker
# finished first.

# THE REAL CERTIFICATE STORE IS NEVER WRITTEN. The CLI cases below pass
# `--no-certificate`, and on top of that both store roots are pointed at
# scratch ABSOLUTE directories before any of them runs (the variables
# `certificate_store_roots` reads; `certificate_cli_test.nim` does the same),
# so an edit that drops the flag publishes into scratch, not into the
# developer's `~/.local/state/test-certificates`.
let cliCertificateScratch = absolutePath(getTempDir() / ("ct-orch-events-certs-" &
                                                       $getCurrentProcessId()))
putEnv("TEST_CERTIFICATES_DIR", cliCertificateScratch / "user-root")
putEnv("TEST_CERTIFICATES_SYSTEM_DIR", cliCertificateScratch / "system")

proc cliFixtureDetect(projectRoot: string): ProviderResult[bool] {.gcsafe.} =
  ProviderResult[bool](
    value: fileExists(projectRoot / "tests" / "passes.fixture"))

proc cliFixtureItems(): seq[TestItem] =
  @[fixtureItem("passes", 1, false), fixtureItem("fails", 1, true)]

proc cliFixtureDiscoverProject(projectRoot: string):
    ProviderResult[TestCatalog] {.gcsafe.} =
  ProviderResult[TestCatalog](value: TestCatalog(
    schemaVersion: TestCatalogSchemaVersion, provider: fixtureInfo(true),
    items: cliFixtureItems()))

proc cliFixtureRegistry(): ProviderRegistry =
  ## The in-process fixture provider, with the two discovery procs the CLI's
  ## `discover` step needs — the same leaf-only seam the header justifies:
  ## discovery, orchestration, the `--events` writer and the exit status are
  ## the shipped code.
  var provider = TestProvider(info: fixtureInfo(true))
  provider.detect = cliFixtureDetect
  provider.discoverProject = cliFixtureDiscoverProject
  provider.run = fixtureRun
  ProviderRegistry(providers: @[M1Provider(
    provider: provider, relevantConfigFiles: @[])])

proc cliWorkspace(name: string): string =
  result = getTempDir() / ("ct-orch-events-" & name & "-" &
                           $getCurrentProcessId())
  removeDir(result)
  createDir(result / "tests")
  writeFile(result / "tests" / "passes.fixture", "passes\n")
  writeFile(result / "tests" / "fails.fixture", "fails\n")

proc finishedStatuses(text: string): Table[string, TestResultStatus] =
  ## testId -> status of every `test-finished`, read back with the contracts
  ## READER — the inverse of the writer under test, not a second parser.
  for line in text.splitLines():
    if line.strip().len == 0:
      continue
    let event = eventFromJsonLine(line)
    if event.kind == tekTestFinished and event.status.isSome:
      result[event.testId] = event.status.get

proc finishedOutcome(testId, providerId: string): RunUnitOutcome =
  ## A unit's outcome as ``providerId`` would report it: one passing
  ## ``test-finished`` for ``testId``.
  RunUnitOutcome(providerId: providerId, testId: testId, events: @[TestEvent(
    schemaVersion: TestEventSchemaVersion, kind: tekTestFinished,
    providerId: providerId, runId: testId, testId: testId,
    status: some(tsPassed))])

suite "run events (--events)":
  setup:
    let items = @[
      fixtureItem("alpha", 2, false),
      fixtureItem("beta", 3, true),
      fixtureItem("gamma", 4, false),
      fixtureItem("delta", 5, true),
      fixtureItem("epsilon", 6, false)]
    var registry = fixtureRegistry(canRunSingle = true)
    let units = enumerateRunUnits(fixtureResponse(items), registry)

  test "the event stream does not depend on which worker finished first":
    ## `outcomes` is in COMPLETION order. Two runs of the same suite must
    ## still write the same stream, or a consumer folding it sees two
    ## different runs and a reader cannot diff them.
    let one = runEventsJsonLines(runUnits(registry, units, emptyPartition(),
                                          threads = 1))
    let three = runEventsJsonLines(runUnits(registry, units, emptyPartition(),
                                            threads = 3))
    let again = runEventsJsonLines(runUnits(registry, units, emptyPartition(),
                                            threads = 3))
    check one.len > 0
    check one == three
    check three == again

  test "each unit keeps its own event order, units in test-id order":
    let events = runEvents(runUnits(registry, units, emptyPartition(),
                                    threads = 3))
    check events.len == 5 * 4
    var previous = ""
    for unit in 0 ..< 5:
      let first = events[unit * 4]
      check first.kind == tekRunStarted
      check events[unit * 4 + 1].kind == tekTestStarted
      check events[unit * 4 + 2].kind == tekTestFinished
      check events[unit * 4 + 3].kind == tekRunFinished
      check first.runId > previous
      previous = first.runId

  test "units come out by test id, then provider id, whatever order they finished in":
    ## A worker pool can finish units in any order. Here they finished in a
    ## scrambled one, and two providers reported the same test id. The stream
    ## must still come out in its documented order.
    let runResult = TestRunResult(outcomes: @[
      finishedOutcome("c", "fixture-a"),
      finishedOutcome("a", "zeta"),
      finishedOutcome("b", "fixture-a"),
      finishedOutcome("a", "alpha")])
    var order: seq[string] = @[]
    for event in runEvents(runResult):
      order.add event.testId & "@" & event.providerId
    check order == @["a@alpha", "a@zeta", "b@fixture-a", "c@fixture-a"]

  test "the JSON Lines carry each test's real status":
    let statuses = finishedStatuses(runEventsJsonLines(
      runUnits(registry, units, emptyPartition(), threads = 2)))
    check statuses.len == 5
    for item in items:
      let expected =
        if item.selector.endsWith("::fail"): tsFailed else: tsPassed
      check statuses.getOrDefault(item.id, tsSkipped) == expected

  test "ct-test test run --events writes one test-finished per test, with its status":
    ## END TO END THROUGH THE CLI: `runCtTest`, the same entry point the
    ## `ct-test` binary calls (and that `ct test run` hands to), with the
    ## argument vector the desktop host's main process sends.
    let workspace = cliWorkspace("cli")
    let eventsPath = workspace & "-out" / "events.jsonl"
    removeDir(workspace & "-out")
    try:
      let code = runCtTest(@["test", "run", "--workspace", workspace,
                             "--threads", "2", "--no-certificate",
                             "--events", eventsPath],
                           cliFixtureRegistry(), newDiscoveryCache())
      # One test failed, so the run says so in its exit status.
      check code == ExitTestsFailed
      check fileExists(eventsPath)
      let statuses = finishedStatuses(readFile(eventsPath))
      let passing = fixtureItem("passes", 1, false)
      let failing = fixtureItem("fails", 1, true)
      check statuses.len == 2
      check statuses.getOrDefault(passing.id, tsSkipped) == tsPassed
      check statuses.getOrDefault(failing.id, tsSkipped) == tsFailed
      # And nothing was published anywhere, scratch included.
      check not dirExists(cliCertificateScratch / "user-root")
    finally:
      removeDir(workspace)
      removeDir(workspace & "-out")

  test "--events without a path is an argument error, and runs nothing":
    let workspace = cliWorkspace("missing-value")
    # `--summary` rides along as the witness that nothing ran: the summary is
    # written only after the tests have run, so a file there would mean the
    # argument error was reported and the run went ahead anyway.
    let summaryPath = workspace & "-out" / "summary.json"
    removeDir(workspace & "-out")
    try:
      check runCtTest(@["test", "run", "--workspace", workspace,
                        "--no-certificate", "--summary", summaryPath,
                        "--events"],
                      cliFixtureRegistry(), newDiscoveryCache()) ==
        ExitTestsFailed
      check not fileExists(summaryPath)
    finally:
      removeDir(workspace)
      removeDir(workspace & "-out")

  test "the usage text names --events":
    check "--events <path>" in ctTestUsageMessage()

suite "--partition on the command line":
  test "a partition file that does not exist is an argument error, and runs nothing":
    ## ``ct-test test run`` reports a bad ``--partition`` as an argument error:
    ## the ``errors`` document and exit 1, before any test runs. A file that
    ## does not exist is a bad ``--partition`` too, and must not escape as an
    ## I/O error instead. As in the ``--events`` case above, ``--summary`` is
    ## the witness that nothing ran.
    let workspace = cliWorkspace("missing-partition")
    let summaryPath = workspace & "-out" / "summary.json"
    let missing = workspace & "-out" / "no-such-partition.txt"
    removeDir(workspace & "-out")
    try:
      check runCtTest(@["test", "run", "--workspace", workspace,
                        "--no-certificate", "--summary", summaryPath,
                        "--partition", "file:" & missing],
                      cliFixtureRegistry(), newDiscoveryCache()) ==
        ExitTestsFailed
      check not fileExists(summaryPath)
    finally:
      removeDir(workspace)
      removeDir(workspace & "-out")
