import std/[algorithm, os, osproc, sequtils, strutils, tables, unittest]

import contracts
import ct_test
import discovery
import release_gate

proc providerIds(registry: ProviderRegistry): seq[string] =
  registry.providers.mapIt(it.provider.info.id)

proc gateProviderIds(): seq[string] =
  ProviderGateEntries.mapIt(it.providerId)

proc readExisting(path: string): string =
  if not fileExists(path):
    raise newException(IOError, "missing required file: " & path)
  readFile(path)

proc sourceBundle(entry: ProviderGateEntry): string =
  result.add readExisting(entry.providerTest)
  for path in entry.sourceFiles:
    result.add "\n"
    result.add readExisting(path)

proc fixtureJsonFiles(root: string): seq[string] =
  if not dirExists(root):
    return @[]
  for path in walkDirRec(root):
    if path.endsWith(".json"):
      result.add path

proc laneFilesFor(lane: string): seq[string] =
  ## Ask `ci/lib/test-lane-files.sh` what a lane ACTUALLY runs, rather than
  ## pattern-matching the shell that computes it.
  ##
  ## A plain `proc` is correct here because it only COMPUTES. Nothing in it
  ## calls `check`: `std/unittest`'s `check` needs `testStatusIMPL` in scope to
  ## mark a case failed, and inside a `proc` there is none, so a failing
  ## `check` prints its message, sets `programResult` and lets the case report
  ## `[OK]`. That is the first defect variant this campaign found; the
  ## assertions live in the `template` below for exactly that reason.
  let (output, exitCode) = execCmdEx(
    "bash -c 'source ci/lib/test-lane-files.sh && test_lane_files " & lane & "'")
  if exitCode != 0:
    raise newException(IOError,
      "could not resolve lane '" & lane & "': " & output)
  for line in output.splitLines:
    let trimmed = line.strip()
    if trimmed.len > 0:
      result.add trimmed

template checkCliLaneCovers(gateTests: untyped) =
  ## Assert that `src/tests/cli` is actually REACHED by a lane, end to end.
  ##
  ## A `template`, not a `proc`, and that distinction is load-bearing: `check`
  ## only marks a case failed where `testStatusIMPL` is in scope, which is
  ## inside a `test` body. A template is inlined into that body; a proc is not,
  ## and every `check` in it would print-but-not-fail. Measured on this very
  ## helper with the recipe/runner link severed: as a proc, 5 OK / 0 FAILED; as
  ## a template, 2 OK / 3 FAILED.
  ##
  ## What it replaced: `justfile.contains("find src/tests/cli -name '*_test.nim'")`
  ## — a literal match on the glob's text, which pinned WHERE the glob was
  ## written rather than THAT the directory is covered. The glob now lives in
  ## `ci/lib/test-lane-files.sh`, so that string moved and three gate cases went
  ## red without a single test losing coverage.
  ##
  ## The replacement pins two links and then ASKS for the third rather than
  ## grepping for it:
  ##   1. the recipe exists and delegates to the shared runner (justfile text —
  ##      there is nothing else to interrogate there);
  ##   2. the lane, actually executed, lists every gate file by path. This is
  ##      immune to how the lane spells its glob (quoting style, `find` vs a
  ##      helper, one pattern or three), which a third pinned literal was not.
  ##
  ## `src/tests/cli` is two lanes: `cli-record`, and `cli-record-native` for
  ## the suites that need the native backend (run in the rr CI job, the only
  ## one that provides it). A gate file must be in one of them.
  check fileExists("justfile")
  let justfileText = readExisting("justfile")
  check justfileText.contains("test-cli-record:")
  check justfileText.contains("run-nim-test-lane.sh cli-record\n")
  check justfileText.contains("test-cli-record-native:")
  check justfileText.contains("run-nim-test-lane.sh cli-record-native\n")

  let laneSet = laneFilesFor("cli-record") & laneFilesFor("cli-record-native")
  # A lane that resolves to nothing would make every membership check below
  # vacuously... false, actually — but say it out loud anyway, because an empty
  # lane is a different bug from a missing file and deserves its own message.
  check laneSet.len > 0
  for gatePath in gateTests:
    checkpoint(gatePath)
    check laneSet.contains(gatePath)

proc checkNoHardSkips(path: string) =
  let text = readExisting(path)
  check "test.skip(" notin text
  check "test.skip \"" notin text
  check ".skip(" notin text
  check "skip()" notin text
  check ".only(" notin text

suite "ct-test M16 release gate":
  test "release_gate_checks_all_declared_capabilities":
    let registry = newDefaultProviderRegistry()
    let registryIds = registry.providerIds.sorted
    let gateIds = gateProviderIds().sorted

    check registryIds == gateIds
    check TestCatalogSchemaVersion == DiscoverSchemaVersion

    let generated = supportMatrixMarkdown(registry)
    check fileExists(SupportMatrixPath)
    check readFile(SupportMatrixPath).strip(leading = false) ==
      generated.strip(leading = false)

    for jsonPath in fixtureJsonFiles("src/ct_test/fixtures"):
      let text = readFile(jsonPath)
      if text.contains("\"schemaVersion\""):
        check text.contains("\"schemaVersion\": " & $TestCatalogSchemaVersion)

    let byProvider = gateEntryByProvider()
    for info in registry.providerInfoSorted:
      checkpoint(info.id)
      check byProvider.hasKey(info.id)
      let entry = byProvider[info.id]
      check fileExists(entry.researchDoc)
      check fileExists(entry.providerTest)
      for source in entry.sourceFiles:
        check fileExists(source)
      if not entry.heavy:
        check dirExists(entry.fixturePath)
      else:
        check entry.providerTest.contains("m13_smart_contract")

      let bundle = sourceBundle(entry)
      for capability in capabilityNames(info.capabilities):
        checkpoint(info.id & " capability " & capability)
        let fieldName = case capability
          of "discover-project": "canDiscoverProject"
          of "discover-file": "canDiscoverFile"
          of "locate-tests": "canLocateTests"
          of "run-project": "canRunProject"
          of "run-file": "canRunFile"
          of "run-single": "canRunSingle"
          of "record-project": "canRecordProject"
          of "record-file": "canRecordFile"
          of "record-single": "canRecordSingle"
          of "per-test-output": "canCapturePerTestOutput"
          of "trace-entry-map": "canMapTraceEntryPoints"
          of "structured-events": "emitsStructuredEvents"
          else: capability
        check bundle.contains(fieldName) or bundle.contains(capability)

      if info.capabilities.claimsRecord:
        check bundle.contains("recordResult") or
          bundle.contains("record_trace_artifacts") or
          bundle.contains("recordCommand(")
        check bundle.contains("tekRecordingCreated")
        check bundle.contains("non-empty .ct artifact") or
          bundle.contains("getFileSize") or
          bundle.contains("recordedArtifactPath")

    for corePath in CoreViewModelGateTests:
      checkpoint(corePath)
      check fileExists(corePath)
      checkNoHardSkips(corePath)

  test "cli_record_gate_tests_exist_and_are_registered":
    # Same gate contract as CoreViewModelGateTests, for the `ct record`
    # dispatch lane: the files must exist and must not be skip-disabled.
    for cliPath in CliRecordGateTests:
      checkpoint(cliPath)
      check fileExists(cliPath)
      checkNoHardSkips(cliPath)

    # ... and a gate entry with no runner is the "registered in only one place
    # runs nowhere" failure this repo has hit repeatedly, so the lane that
    # reaches these files is asserted here rather than assumed.
    checkCliLaneCovers(CliRecordGateTests)

  test "cli_review_gate_tests_exist_and_are_registered":
    # RV-1: the `ct review` CLI lane.  Same contract as the record lane, and
    # deliberately the same runner — `test-cli-record`'s glob covers the whole
    # of `src/tests/cli` — so the "registered in only one place runs nowhere"
    # failure cannot recur here either.
    for cliPath in CliReviewGateTests:
      checkpoint(cliPath)
      check fileExists(cliPath)
      checkNoHardSkips(cliPath)

    checkCliLaneCovers(CliReviewGateTests)

  test "cli_agent_gate_tests_exist_and_are_registered":
    # RV-7: the `ct agent` CLI lane, on the same runner as the two above.
    for cliPath in CliAgentGateTests:
      checkpoint(cliPath)
      check fileExists(cliPath)
      checkNoHardSkips(cliPath)

    checkCliLaneCovers(CliAgentGateTests)

  test "cli_lang_contract_gate_tests_exist_and_are_registered":
    # The `Lang` ordinal contract and its successor domain types, on the same
    # runner as the three lanes above.
    for cliPath in CliLangContractGateTests:
      checkpoint(cliPath)
      check fileExists(cliPath)
      checkNoHardSkips(cliPath)

    checkCliLaneCovers(CliLangContractGateTests)

    # The four-axis types have a SECOND required runner, on a DIFFERENT
    # BACKEND.  `src/common/target_axes.nim` and `src/common/target_assessment.nim`
    # exist to be reachable from every front end — that is the whole reason they
    # are importable modules in `src/common/` rather than additions to the
    # `include`-only `common_lang.nim` — so a build that only succeeds on the C
    # backend has not delivered the property.  Compiling is itself part of the
    # assertion: a stray `std/jsffi` or `os` dependency fails on one side and
    # nowhere else.
    #
    # Asserted through the LANE, not through the justfile's text, for the reason
    # `checkCliLaneCovers` gives: a literal match pins where a glob is written
    # rather than that the file is covered.  This one was genuinely miscovered
    # when written — `target_axes_js_test.nim` was reached by the C-backend
    # `frontend-native-units` lane (which globs `src/frontend/tests/*_test.nim`)
    # and by NO js lane, so the JS half ran only under `just test-frontend-js`
    # and nothing asserted that it still did.
    const JsAxesTest = "src/frontend/tests/target_axes_js_test.nim"
    check fileExists(JsAxesTest)
    checkNoHardSkips(JsAxesTest)
    let jsLane = laneFilesFor("frontend-js")
    check jsLane.len > 0
    checkpoint(JsAxesTest & " must be in the frontend-js lane")
    check jsLane.contains(JsAxesTest)
    # ... and must NOT be double-claimed by the C-backend lane, which is how it
    # was mis-filed: a JS-backend suite that also runs on C is not the property
    # being asserted, and the reject list is where that is said.
    let nativeLane = laneFilesFor("frontend-native-units")
    checkpoint(JsAxesTest & " must NOT be in the frontend-native-units lane")
    check(not nativeLane.contains(JsAxesTest))

  test "cli_replay_gate_tests_exist_and_are_registered":
    # `ct replay`'s replay-engine options, on the same runner as the CLI
    # lanes above.
    for cliPath in CliReplayGateTests:
      checkpoint(cliPath)
      check fileExists(cliPath)
      checkNoHardSkips(cliPath)

    checkCliLaneCovers(CliReplayGateTests)

  test "cli_surface_gate_tests_exist_and_are_registered":
    # CS-M10's golden of `ct`'s whole command line, on the same runner as the
    # CLI lanes above.
    for cliPath in CliSurfaceGateTests:
      checkpoint(cliPath)
      check fileExists(cliPath)
      checkNoHardSkips(cliPath)

    checkCliLaneCovers(CliSurfaceGateTests)

  test "no_mock_only_gui_test_features":
    for entry in GuiActionGateEntries:
      checkpoint(entry.action)
      check fileExists(entry.mockCoverage)
      let mockText = readExisting(entry.mockCoverage)
      check mockText.contains(entry.action) or
        mockText.contains(entry.visibleSurface) or
        (entry.unsupportedDiagnostic.len > 0 and
          mockText.contains(entry.unsupportedDiagnostic))

      if entry.nonMockCoverage.len > 0:
        check fileExists(entry.nonMockCoverage)
        check entry.nonMockCoverage != entry.mockCoverage
        let nonMockText = readExisting(entry.nonMockCoverage)
        check "mock-only" notin nonMockText.toLowerAscii
      else:
        check entry.unsupportedDiagnostic.len > 0
        check mockText.contains(entry.unsupportedDiagnostic)

# ---------------------------------------------------------------------------
# The helpers the gate decides with
# ---------------------------------------------------------------------------
#
# The case above checks each registered provider by what `capabilityNames` and
# `claimsRecord` say it declares. No registered provider declares some of the
# capabilities, `record-project` among them, so these cases check the helpers
# directly, one capability at a time.

const AllCapabilityNames = [
  "discover-project", "discover-file", "locate-tests",
  "run-project", "run-file", "run-single",
  "record-project", "record-file", "record-single",
  "per-test-output", "trace-entry-map", "structured-events"]
  ## The support matrix's capability names, in the order it lists them.

proc onlyCapability(name: string): TestCapabilities =
  ## Capabilities that declare ``name`` and nothing else.
  case name
  of "discover-project": TestCapabilities(canDiscoverProject: true)
  of "discover-file": TestCapabilities(canDiscoverFile: true)
  of "locate-tests": TestCapabilities(canLocateTests: true)
  of "run-project": TestCapabilities(canRunProject: true)
  of "run-file": TestCapabilities(canRunFile: true)
  of "run-single": TestCapabilities(canRunSingle: true)
  of "record-project": TestCapabilities(canRecordProject: true)
  of "record-file": TestCapabilities(canRecordFile: true)
  of "record-single": TestCapabilities(canRecordSingle: true)
  of "per-test-output": TestCapabilities(canCapturePerTestOutput: true)
  of "trace-entry-map": TestCapabilities(canMapTraceEntryPoints: true)
  of "structured-events": TestCapabilities(emitsStructuredEvents: true)
  else: raise newException(ValueError, "unknown capability: " & name)

suite "release gate helpers":
  test "every declared capability is named, alone or together, in matrix order":
    ## The gate checks coverage for each name in this list, and the support
    ## matrix prints it. A declared capability left out of the list would never
    ## be checked or shown.
    for name in AllCapabilityNames:
      checkpoint name
      check capabilityNames(onlyCapability(name)) == @[name]
    let everything = TestCapabilities(
      canDiscoverProject: true, canDiscoverFile: true, canLocateTests: true,
      canRunProject: true, canRunFile: true, canRunSingle: true,
      canRecordProject: true, canRecordFile: true, canRecordSingle: true,
      canCapturePerTestOutput: true, canMapTraceEntryPoints: true,
      emitsStructuredEvents: true)
    check capabilityNames(everything) == @AllCapabilityNames
    check capabilityNames(TestCapabilities()).len == 0

  test "any one record capability is a record claim, and nothing else is":
    ## The gate fails "record-capable providers that do not verify trace
    ## artifact creation" (the provider guide), so a provider that can record
    ## only a whole project, or only a file, is held to that check as well.
    for name in AllCapabilityNames:
      checkpoint name
      check claimsRecord(onlyCapability(name)) == name.startsWith("record-")
    check not claimsRecord(TestCapabilities())

  test "fileContains looks in an existing file, and a missing file contains nothing":
    let dir = getTempDir() / ("ct-release-gate-helpers-" &
                              $getCurrentProcessId())
    createDir(dir)
    defer: removeDir(dir)
    let note = dir / "note.md"
    writeFile(note, "rust-libtest research note\n")
    check fileContains(note, "libtest")
    check not fileContains(note, "go-test")
    check not fileContains(dir / "missing.md", "libtest")
