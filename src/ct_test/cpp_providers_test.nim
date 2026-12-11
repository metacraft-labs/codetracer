import std/[json, options, os, osproc, sequtils, strutils, unittest]

import contracts
import ct_test
import discovery
import frameworks/cpp_catch2
import frameworks/cpp_common
import frameworks/cpp_ctest
import frameworks/cpp_gtest

proc gtestRoot(): string =
  getCurrentDir() / "src/ct_test/fixtures/cpp_gtest_project"

proc catchRoot(): string =
  getCurrentDir() / "src/ct_test/fixtures/cpp_catch2_project"

proc ctestRoot(): string =
  getCurrentDir() / "src/ct_test/fixtures/cpp_ctest_fallback_project"

proc gtestFile(): string =
  gtestRoot() / "tests/math_test.cpp"

proc catchFile(): string =
  catchRoot() / "tests/math_test.cpp"

proc buildDir(root: string): string =
  root / "build"

proc itemBySelector(catalog: TestCatalog; selector: string): TestItem =
  for item in catalog.items:
    if item.selector == selector:
      return item
  raise newException(ValueError, "missing selector: " & selector)

proc selectors(catalog: TestCatalog): seq[string] =
  catalog.items.mapIt(it.selector)

proc eventsOfKind(events: seq[TestEvent]; kind: TestEventKind): seq[TestEvent] =
  for event in events:
    if event.kind == kind:
      result.add event

proc checkNonEmptyCtArtifact(events: seq[TestEvent]; label: string): string =
  let created = events.eventsOfKind(tekRecordingCreated)
  check created.len == 1
  if created.len == 0 or created[0].trace.isNone:
    return ""
  let trace = created[0].trace.get
  var candidates: seq[string] = @[]
  if trace.recordingId.len > 0:
    candidates.add trace.path / (trace.recordingId & ".ct")
  if trace.traceId.len > 0 and trace.traceId != trace.recordingId:
    candidates.add trace.path / (trace.traceId & ".ct")
  for path in candidates:
    if fileExists(path):
      let size = getFileSize(path)
      checkpoint(label & " .ct artifact: " & path & " (" & $size & " bytes)")
      check size > 0
      return path
  checkpoint(label & " missing .ct artifact; candidates: " & $candidates)
  check false
  ""

proc configureAndBuild(root: string): tuple[ok: bool; output: string] =
  # Start from a clean build tree: a CMakeCache.txt left by a previous run
  # (e.g. a checkout at a different absolute path, or a stale artifact) makes
  # cmake abort with "source/binary dir does not match the cache". Removing it
  # first keeps the configure reproducible regardless of prior state.
  removeDir(buildDir(root))
  createDir(buildDir(root))
  # GoogleTest / Catch2 are provided by the campaign dev shell (the
  # codetracer-toolchains `gtest` / `catch2` packages, exported on
  # CMAKE_PREFIX_PATH by nix/shells/main.nix). The fixtures therefore configure
  # with a bare `cmake -S . -B build`: `find_package(GTest)` /
  # `find_package(Catch2)` resolve via config mode from CMAKE_PREFIX_PATH with
  # no `-DGTest_DIR` / `-DCatch2_DIR` overrides. Running these tests outside the
  # dev shell (where the frameworks are absent) is expected to fail the
  # configure step — that is the same PATH/discovery code path end users hit.
  var cmakeArgs = "cmake -S . -B build"
  # Build the fixtures with the toolchains' wrapped clang (exported as
  # CT_TEST_CC / CT_TEST_CXX by nix/shells/main.nix) so the fixture objects link
  # against the gtest / catch2 packages with a matching C++ ABI. The dev shell's
  # generic CC=clang / CXX=clang++ point at an unwrapped clang without stdlib
  # search paths, and the GNU gcc that cmake would otherwise auto-detect uses a
  # libstdc++ ABI incompatible with the libc++/clang-built frameworks. When the
  # env vars are unset (e.g. cmake-only smoke runs) cmake falls back to its
  # default detection.
  let
    ctTestCc = getEnv("CT_TEST_CC")
    ctTestCxx = getEnv("CT_TEST_CXX")
  if ctTestCc.len > 0:
    cmakeArgs.add " -DCMAKE_C_COMPILER=" & quoteShell(ctTestCc)
  if ctTestCxx.len > 0:
    cmakeArgs.add " -DCMAKE_CXX_COMPILER=" & quoteShell(ctTestCxx)
  let configure = execCmdEx(cmakeArgs, options = {poUsePath},
      workingDir = root)
  if configure.exitCode != 0:
    return (false, configure.output)
  let build = execCmdEx("cmake --build build", options = {poUsePath},
      workingDir = root)
  let output = "configure:\n" & configure.output & "\nbuild:\n" & build.output
  (build.exitCode == 0, output)

proc requireBuilt(root: string) =
  let built = configureAndBuild(root)
  if not built.ok:
    checkpoint(built.output)
  check built.ok

proc compileCtTestBinary(name: string): string =
  let binary = getTempDir() / (name & "-" & $getCurrentProcessId())
  let compile = execCmdEx(
    "nim c --hints:off --warnings:off --nimcache:/tmp/ct-nim-cache/" & name &
    " -o:" & quoteShell(binary) & " src/ct_test/ct_test.nim",
    options = {poUsePath},
    workingDir = getCurrentDir())
  if compile.exitCode != 0:
    checkpoint(compile.output)
  check compile.exitCode == 0
  if fileExists(binary):
    binary
  else:
    binary & ".out"

suite "ct-test M10 C/C++ GoogleTest Catch2 CTest providers":
  test "gtest_macro_source_range_maps_to_listed_test":
    check hasGoogleTestProject(gtestRoot())
    let listed = @["MathTest.AddsNumbers", "CalculatorFixture.UsesFixtureState",
      "MathTest.MultiLineMacro"]
    let catalog = gtestFileCatalog(gtestRoot(), gtestFile(), listed).value
    check catalog.provider.id == "cpp-gtest"
    check catalog.provider.capabilities.canRunSingle
    check catalog.provider.capabilities.canRecordSingle
    let validation = catalog.validateCatalog
    checkpoint($validation.errors)
    check validation.valid

    let adds = catalog.itemBySelector("MathTest.AddsNumbers")
    check adds.range.startLine == 12
    check adds.range.startColumn == 1
    check adds.location.confidence == lcHigh

    let fixture = catalog.itemBySelector("CalculatorFixture.UsesFixtureState")
    check fixture.range.startLine == 16
    check "test_f" in fixture.tags

    let multiline = catalog.itemBySelector("MathTest.MultiLineMacro")
    check multiline.range.startLine == 24
    check multiline.range.endLine == 25

    let allSelectors = catalog.selectors
    check "CommentedOut.IsIgnored" notin allSelectors
    check "StringLiteral.IsIgnored" notin allSelectors
    check catalog.items.len == 3

  test "Catch2 parser discovers TEST_CASE SCENARIO and SECTION context":
    check hasCatch2Project(catchRoot())
    let catalog = catch2FileCatalog(catchRoot(), catchFile(),
      @["multiplication works", "zero multiplication"]).value
    check catalog.provider.id == "cpp-catch2"
    let validation = catalog.validateCatalog
    checkpoint($validation.errors)
    check validation.valid

    let testCase = catalog.itemBySelector("multiplication works")
    check testCase.range.startLine == 7
    check testCase.location.confidence == lcHigh
    check "[math][fast]" in testCase.tags

    let section = catalog.itemBySelector("multiplication works / identity")
    check section.kind == tikSuite
    check section.range.startLine == 10
    check "section" in section.tags

    check catalog.itemBySelector("zero multiplication").range.startLine == 15
    check "commented out" notin catalog.selectors.join("\n")
    check "string literal" notin catalog.selectors.join("\n")

  test "framework list output parsers normalize native selectors":
    let gtestOutput = """
MathTest.
  AddsNumbers
  MultiLineMacro
CalculatorFixture.
  UsesFixtureState
"""
    check parseGTestListOutput(gtestOutput) == @[
      "MathTest.AddsNumbers",
      "MathTest.MultiLineMacro",
      "CalculatorFixture.UsesFixtureState"]

    let catchOutput = """
All available test cases:
  multiplication works
      [math][fast]
  zero multiplication
2 test cases
"""
    check parseCatch2ListOutput(catchOutput) == @[
      "multiplication works", "zero multiplication"]

    let ctestOutput = """
Test project /tmp/build
  Test #1: fallback_smoke
  Test #2: fallback_named_arg
"""
    check parseCTestListOutput(ctestOutput) == @[
      "fallback_smoke", "fallback_named_arg"]

  test "command construction covers single file and project scopes":
    check buildCppCommand(cfkGoogleTest, gtestRoot(), gtestFile(),
        "MathTest.AddsNumbers", ccsSingle)[^1] ==
      "--gtest_filter=MathTest.AddsNumbers"
    check buildCppCommand(cfkCatch2, catchRoot(), catchFile(),
        "multiplication works", ccsSingle)[^1] == "multiplication works"
    check buildCppCommand(cfkCTest, ctestRoot(), "", "fallback_smoke",
        ccsSingle) == @["ctest", "--test-dir", ctestRoot() / "build",
          "--output-on-failure", "-R", "^fallback_smoke$"]

  test "real CMake GoogleTest fixture builds lists and runs one test":
    requireBuilt(gtestRoot())
    let exe = findBuiltExecutable(gtestRoot(), "gtest")
    check exe.len > 0
    let listed = execCmdEx(quoteShell(exe) & " --gtest_list_tests",
      options = {poUsePath}, workingDir = gtestRoot())
    if listed.exitCode != 0:
      checkpoint(listed.output)
    check listed.exitCode == 0
    check "MathTest." in listed.output
    check "AddsNumbers" in listed.output

    let catalog = gtestFileCatalog(gtestRoot(), gtestFile(),
      parseGTestListOutput(listed.output)).value
    let item = catalog.itemBySelector("MathTest.AddsNumbers")
    let runResult = newCppGTestM1Provider().provider.run(TestScope(
      kind: tskSingle,
      projectRoot: gtestRoot(),
      file: gtestFile(),
      testId: item.id,
      selector: item.selector))
    if runResult.diagnostics.len > 0:
      checkpoint($runResult.diagnostics)
      checkpoint($runResult.value)
    check runResult.diagnostics.len == 0
    check runResult.value.eventsOfKind(tekTestFinished)[0].status.get == tsPassed
    for event in runResult.value:
      check event.validateEvent.valid

  test "real CMake Catch2 fixture builds lists and runs one test":
    requireBuilt(catchRoot())
    let exe = findBuiltExecutable(catchRoot(), "catch2")
    check exe.len > 0
    let listed = execCmdEx(quoteShell(exe) & " --list-tests",
      options = {poUsePath}, workingDir = catchRoot())
    if listed.exitCode != 0:
      checkpoint(listed.output)
    check listed.exitCode == 0
    check "multiplication works" in listed.output

    let catalog = catch2FileCatalog(catchRoot(), catchFile(),
      parseCatch2ListOutput(listed.output)).value
    let item = catalog.itemBySelector("multiplication works")
    let runResult = newCppCatch2M1Provider().provider.run(TestScope(
      kind: tskSingle,
      projectRoot: catchRoot(),
      file: catchFile(),
      testId: item.id,
      selector: item.selector))
    if runResult.diagnostics.len > 0:
      checkpoint($runResult.diagnostics)
      checkpoint($runResult.value)
    check runResult.diagnostics.len == 0
    check runResult.value.eventsOfKind(tekTestFinished)[0].status.get == tsPassed
    for event in runResult.value:
      check event.validateEvent.valid

  test "catch2_records_single_test_trace when native recorder is available":
    requireBuilt(catchRoot())
    let catalog = catch2FileCatalog(catchRoot(), catchFile()).value
    let item = catalog.itemBySelector("multiplication works")
    let recordResult = newCppCatch2M1Provider().provider.record(TestScope(
      kind: tskSingle,
      projectRoot: catchRoot(),
      file: catchFile(),
      testId: item.id,
      selector: item.selector))
    if nativeRecorderPrefix().len == 0:
      check recordResult.value.len == 0
      check recordResult.diagnostics.len == 1
      check recordResult.diagnostics[0].message.contains("ct-mcr native recorder is required")
    else:
      if recordResult.diagnostics.len > 0:
        checkpoint($recordResult.diagnostics)
        checkpoint($recordResult.value)
      check recordResult.diagnostics.len == 0
      check recordResult.value.eventsOfKind(tekRecordingCreated).len == 1
      check recordResult.value.eventsOfKind(tekRecordFinished)[0].status.get == tsPassed
      discard recordResult.value.checkNonEmptyCtArtifact("catch2 single-test")
      for event in recordResult.value:
        check event.validateEvent.valid

  test "CTest fallback parses add_test entries and runs one test":
    requireBuilt(ctestRoot())
    let list = execCmdEx("ctest --test-dir build -N", options = {poUsePath},
      workingDir = ctestRoot())
    if list.exitCode != 0:
      checkpoint(list.output)
    check list.exitCode == 0
    check parseCTestListOutput(list.output) == @[
      "fallback_smoke", "fallback_named_arg"]

    let catalog = ctestProjectCatalog(ctestRoot()).value
    check catalog.provider.id == "cpp-ctest"
    check catalog.provider.capabilities.canRunSingle
    check not catalog.provider.capabilities.canDiscoverFile
    check catalog.provider.capabilities.canLocateTests
    check not catalog.provider.capabilities.canRecordSingle
    let validation = catalog.validateCatalog
    checkpoint($validation.errors)
    check validation.valid
    check catalog.itemBySelector("fallback_smoke").file ==
      "build/CTestTestfile.cmake"

    let runResult = newCppCTestM1Provider().provider.run(TestScope(
      kind: tskSingle,
      projectRoot: ctestRoot(),
      selector: "fallback_smoke",
      testId: catalog.itemBySelector("fallback_smoke").id))
    if runResult.diagnostics.len > 0:
      checkpoint($runResult.diagnostics)
      checkpoint($runResult.value)
    check runResult.diagnostics.len == 0
    check runResult.value.eventsOfKind(tekTestFinished)[0].status.get == tsPassed

  test "a failing CTest test finishes as failed rather than reporting nothing":
    ## THE REGRESSION, at the C/C++ seam. `runNativeCommand`'s failure branch
    ## emitted `tekFailure` + `tekRunFinished` and no `tekTestFinished` — and
    ## `tekTestFinished` is the only kind `run_orchestration.summarize` and
    ## `certificate_issuance.recordUnitResult` count. A suite in which every
    ## gtest/catch2/ctest unit failed therefore reported `executed 0, failed 0`
    ## and took the "nothing executed" verdict (exit 2) instead of "failed"
    ## (exit 1) — a real failure reported as an absence, and the one thing exit
    ## code 2 exists to keep distinct.
    ##
    ## Grounded in test-certificates-spec Standard.md §3.1 (`passed` is the
    ## only value supporting a positive claim) and §8 (a producer must not
    ## claim targets that did not run).
    ##
    ## The fixture is a scratch CTest project rather than the checked-in one:
    ## the CTest case above pins `cpp_ctest_fallback_project`'s exact test list
    ## (`fallback_smoke`, `fallback_named_arg`), so adding a failing entry
    ## there would redden a case that has nothing to do with failure
    ## reporting. It declares `project(... NONE)` and drives `cmake -E
    ## false` / `cmake -E true`, so it needs cmake and ctest — which this
    ## suite already requires — and no C++ compiler, no gtest and no catch2.
    ## Both statuses are asserted from the same project so a change that
    ## flipped every unit to failed would be caught too.
    let root = getTempDir() / ("ct-cpp-ctest-failing-" &
        $getCurrentProcessId())
    removeDir(root)
    createDir(root)
    defer: removeDir(root)
    writeFile(root / "CMakeLists.txt", """
cmake_minimum_required(VERSION 3.16)
project(ct_failing_ctest_fixture NONE)
enable_testing()
add_test(NAME deliberate_failure COMMAND ${CMAKE_COMMAND} -E false)
add_test(NAME deliberate_success COMMAND ${CMAKE_COMMAND} -E true)
""")
    let configure = execCmdEx("cmake -S . -B build", options = {poUsePath},
        workingDir = root)
    if configure.exitCode != 0:
      checkpoint(configure.output)
    require configure.exitCode == 0

    let catalog = ctestProjectCatalog(root).value
    check catalog.selectors == @["deliberate_failure", "deliberate_success"]

    let failing = newCppCTestM1Provider().provider.run(TestScope(
      kind: tskSingle,
      projectRoot: root,
      selector: "deliberate_failure",
      testId: catalog.itemBySelector("deliberate_failure").id))

    # Reported in BOTH registers, and neither substitutes for the other: a
    # diagnostic a human reads, and the finished event the counters read.
    check failing.diagnostics.len == 1
    check failing.diagnostics[0].severity == dsError
    check failing.diagnostics[0].message.contains(
      "native test execution failed with exit code")

    let failureEvents = failing.value.eventsOfKind(tekFailure)
    check failureEvents.len == 1
    if failureEvents.len == 1:
      check failureEvents[0].status.get == tsFailed
      check failureEvents[0].message.contains(
        "native test command exited with")

    let finished = failing.value.eventsOfKind(tekTestFinished)
    check finished.len == 1
    if finished.len == 1:
      check finished[0].status.get == tsFailed

    let runFinished = failing.value.eventsOfKind(tekRunFinished)
    check runFinished.len == 1
    if runFinished.len == 1:
      check runFinished[0].status.get == tsFailed

    for event in failing.value:
      check event.validateEvent.valid

    # The passing path from the same project, unchanged: one finished test,
    # `tsPassed`, no failure event and no diagnostic.
    let passing = newCppCTestM1Provider().provider.run(TestScope(
      kind: tskSingle,
      projectRoot: root,
      selector: "deliberate_success",
      testId: catalog.itemBySelector("deliberate_success").id))
    if passing.diagnostics.len > 0:
      checkpoint($passing.diagnostics)
    check passing.diagnostics.len == 0
    check passing.value.eventsOfKind(tekFailure).len == 0
    let passingFinished = passing.value.eventsOfKind(tekTestFinished)
    check passingFinished.len == 1
    if passingFinished.len == 1:
      check passingFinished[0].status.get == tsPassed

  test "default CLI JSON includes C++ providers":
    let executable = compileCtTestBinary("ct-test-m10-cpp-cli")
    let output = execProcess(
      executable,
      args = @["test", "discover", "--file", gtestFile(), "--json"],
      options = {poUsePath},
      workingDir = gtestRoot())
    let node = parseJson(output)
    check node["schemaVersion"].getInt == 1
    check node["catalogs"].len >= 1
    check node["catalogs"][0]["provider"]["id"].getStr == "cpp-gtest"

  test "GoogleTest parser reports each macro as an unreconciled case":
    ## `parseGoogleTestDeclarations` reads source text only. Every TEST,
    ## TEST_F or TEST_P call becomes one case named in gtest's own filter
    ## spelling "Suite.Name", located at the macro call (a call split over
    ## several lines spans them) and tagged with its macro. Whether that
    ## selector is one the built binary lists is decided afterwards, by the
    ## file catalog (`gtestFileCatalog`, from `--gtest_list_tests` output), so
    ## nothing straight from the parser may claim to be reconciled. The
    ## Catch2 parser keeps the same contract.
    let decls = parseGoogleTestDeclarations("""
TEST(MathTest, AddsNumbers) {}
TEST_P(ParamTest,
       HandlesValue) {}
""")
    check decls.mapIt(it.selector) == @[
      "MathTest.AddsNumbers", "ParamTest.HandlesValue"]
    check decls.mapIt(it.parentSelector) == @["MathTest", "ParamTest"]
    check decls.mapIt(it.tags) == @[@["test"], @["test_p"]]
    check decls.mapIt(it.line) == @[1, 2]
    check decls.mapIt(it.column) == @[1, 1]
    check decls.mapIt(it.endLine) == @[1, 3]
    check decls.allIt(not it.reconciled)

    let catchDecls = parseCatch2Declarations("""
TEST_CASE("adds") {
  SECTION("zero") {}
}
""")
    check catchDecls.mapIt(it.selector) == @["adds", "adds / zero"]
    check catchDecls.allIt(not it.reconciled)

  test "freshly discovered C++ catalog items are not stale":
    ## A file catalog is built from the file as it is now, so none of its
    ## items is stale. `stale` (with its `staleReason`) is how a consumer
    ## such as the test explorer marks an item the source no longer has, and
    ## it is copied into the run store's record of the test; a provider that
    ## set it at discovery would mark every test of a file it just parsed as
    ## out of date. `validateCatalog` only rejects a `staleReason` without
    ## `stale`, so this is pinned here.
    let gtestCatalog = gtestFileCatalog(gtestRoot(), gtestFile()).value
    let catchCatalog = catch2FileCatalog(catchRoot(), catchFile()).value
    check gtestCatalog.items.len == 3
    check catchCatalog.items.len == 3
    for item in gtestCatalog.items & catchCatalog.items:
      checkpoint(item.id)
      check not item.stale
      check item.staleReason.len == 0

  test "GoogleTest detection finds a TEST macro anywhere in a source file":
    ## Detection does not need GoogleTest named in CMakeLists.txt or a direct
    ## `#include <gtest/...>` (the include often comes through a project
    ## header): a `TEST(` call written after other code in any C/C++ source
    ## claims the project, and a project whose sources declare no gtest
    ## macro is not claimed.
    let scratch = getTempDir() / ("ct-cpp-gtest-detect-" &
        $getCurrentProcessId())
    removeDir(scratch)
    defer: removeDir(scratch)
    # One root per answer: the workspace file set is resolved once per root
    # and memoized (`workspace_scope`), so each root is complete before it is
    # first asked about.
    let withTest = scratch / "with-test"
    let withoutTest = scratch / "without-test"
    createDir(withTest / "tests")
    createDir(withoutTest / "src")
    writeFile(withTest / "tests" / "math_test.cpp", """
#include "test_support.h"

int add(int left, int right) { return left + right; }

TEST(MathTest, AddsNumbers) {
  EXPECT_EQ(add(2, 3), 5);
}
""")
    writeFile(withoutTest / "src" / "math.cpp",
      "int add(int left, int right) { return left + right; }\n")
    check hasGoogleTestProject(withTest)
    check not hasGoogleTestProject(withoutTest)

  test "GoogleTest list parser ignores lines printed before the first suite":
    ## `--gtest_list_tests` output can start with lines that are not gtest's
    ## listing: gtest_main's "Running main() from ..." and whatever the
    ## binary prints before gtest lists anything (a custom main's banner, a
    ## static initializer's log line). Only a line under a "Suite." header
    ## names a test, so an early line must not become a selector with an
    ## empty suite such as ".Initializing".
    let output = """
Running main() from gmock_main.cc
Initializing test environment
  using fixture data from ./data
MathTest.
  AddsNumbers
  MultiLineMacro
"""
    check parseGTestListOutput(output) == @[
      "MathTest.AddsNumbers", "MathTest.MultiLineMacro"]

  test "Catch2 list parser reads a filtered listing":
    ## Given a test spec, `--list-tests` prints "Matching test cases:" where
    ## an unfiltered listing prints "All available test cases:", and it ends
    ## with "N matching test case(s)". Either header opens the list of
    ## names; neither a header nor the count is a test name.
    let output = """
Matching test cases:
  multiplication works
      [math][fast]
  zero multiplication
2 matching test cases
"""
    check parseCatch2ListOutput(output) == @[
      "multiplication works", "zero multiplication"]

  test "Catch2 names resolve escapes and never take in the closing quote":
    ## A TEST_CASE name is the value of its C++ string literal: `\"` inside
    ## it is a quote character of the name. While a name is being typed, an
    ## editor that auto-closes `")` leaves a buffer ending in
    ## `TEST_CASE("dir\")`; that last backslash has nothing left to escape,
    ## so the name keeps it, and the literal's closing quote is never read
    ## into the name.
    let escaped = parseCatch2Declarations("TEST_CASE(\"says \\\"hi\\\"\") {}\n")
    check escaped.mapIt(it.name) == @["says \"hi\""]
    let typing = parseCatch2Declarations("TEST_CASE(\"dir\\\")")
    check typing.mapIt(it.name) == @["dir\\"]
