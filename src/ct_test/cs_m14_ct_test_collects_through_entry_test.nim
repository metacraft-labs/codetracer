## `ct test` collects Nim tests through the tests entry: it builds a Nim test
## source itself, asks the binary `--entrypoint=tests --list` for its tests,
## and runs each by name with `--entrypoint=tests --run-exact=<name>`
## (`frameworks/nim_tests_entry.nim`).
##
## WHAT IS CHECKED
##
##   * `ct test discover` on a Nim test source, and on the project, returns
##     exactly the names the built binary's `--list` prints, for a binary
##     that answers the entry through nim-entrypoints (`testCase`), for one
##     that answers it through the `ct_test_unittest_parallel` shim, and for a
##     plain `std/unittest` binary built with the codetracer Nim fork, whose
##     `std/unittest` answers the entry itself (`std/unittest` suites, named
##     `<suite>::<test>` or `<test>`).
##   * `ct test run` runs one test by its listed name: the run executes that
##     test and no other (each test prints a marker of its own), a failing
##     test fails the run with exit 1 and fails only itself, and a plain
##     `std/unittest` test that calls `skip` is reported skipped, not passed
##     (the result file the fork writes under `NIMTEST_RESULT_FILE`).
##   * The result-file reading itself (`parseEntryResult`, `entryOutcome`):
##     the exit code decides pass and fail, a `SKIP` only refines an exit 0,
##     and a contradicting or malformed file leaves the exit code standing
##     with a note.
##
## NEGATIVE CONTROLS
##
##   * A binary without the entry that would pass vacuously if it were
##     trusted. The fixture's `test_legacy.nim` is built (its import scan
##     sees `std/unittest`, named only under `when false:`) against
##     `legacy_unittest.nim`, a stand-in for a `std/unittest` that predates
##     the tests entry. MOCK, AND WHY: no such `std/unittest` is in reach.
##     The dev shell's `nim` is the codetracer fork, whose `std/unittest`
##     answers the entry, and a test may not fetch another Nim. The stand-in
##     reproduces exactly the observable behaviour of the fork's builds before
##     4fda9ccd that the probe exists for: `--list` prints the tests' names,
##     every other argument is read as an exact test filter, so
##     `--entrypoint=list` prints nothing and `--entrypoint=tests
##     --run-exact=math::mul` runs nothing and exits 0 although `math::mul`
##     fails. Those answers are asserted on the binary itself, so the control
##     is known to be able to see a vacuous pass. ct test must not list it per
##     test: its tests come from the lexical scan, marked not-runnable, and
##     the run refuses them (exit 2, nothing executed), never reporting
##     `math::mul` as passed.
##   * A source that imports nothing able to answer the entry, which is never
##     built, and a shim source that does not compile: discovery falls back
##     to the lexical scan, and the run refuses their tests as it always has.
##
## PREREQUISITES -- supplied, never waived (a missing one FAILS the suite with
## the remedy; nothing here skips):
##
##   * `nim` on PATH (the dev shell's), the codetracer Nim fork from 4fda9ccd
##     on, whose `std/unittest` answers the tests entry (its
##     `lib/pure/unittest.nim` mentions `--run-exact`);
##   * nim-entrypoints with `--run-exact`: `$ENTRYPOINTS_SRC` (its `src`),
##     else the workspace sibling `../nim-entrypoints/src`;
##   * reprobuild's `ct_test_unittest_parallel` with the tests entry:
##     `$CT_TEST_UNITTEST_PARALLEL_SRC` (its `src`), else the workspace
##     sibling `../reprobuild/libs/ct_test_unittest_parallel/src`.
##
## Apart from the stand-in above, no mocks: the fixtures are real Nim sources
## compiled by the real `nim`, the CLI is `runCtTest` (what `ct test` and `ct-test` call), and the outcomes are
## read from the run's own `--summary` and `--events` files. The fixture
## project is written to a temporary directory so that this repository's own
## `config.nims` does not apply to its compiles; its `config.nims` puts the two
## sources on the search path, as a user's project would.

import std/[json, os, sequtils, strutils, tempfiles, unittest]

import ct_test
import contracts
import discovery
import process_exec
import run_orchestration
import nim_entry_test_support
import frameworks/nim_tests_entry

const
  ShimSource = """
import ct_test_unittest_parallel

suite "math":
  test "add":
    echo "CSM14CT math::add"
    check 1 + 1 == 2

  test "mul":
    echo "CSM14CT math::mul"
    check 2 * 2 == 5

test "loose":
  echo "CSM14CT loose"
"""
  EntrySource = """
import entrypoints
import entrypoints/tests

testCase "alpha":
  echo "CSM14CT alpha"

testCase "beta":
  echo "CSM14CT beta"
  doAssert 2 * 2 == 5, "beta fails"

main:
  echo "CSM14CT main"
"""
  LegacyFramework = """
## Stand-in for a std/unittest that predates the tests entry; see the
## header of the ct test suite that writes it.
import std/os

var
  legacyTests: seq[tuple[name: string; body: proc () {.closure.}]]
  legacySuite = ""

template suite*(name: string; body: untyped) =
  legacySuite = name
  body
  legacySuite = ""

template test*(name: string; body: untyped) =
  legacyTests.add((
    (if legacySuite.len > 0: legacySuite & "::" & name else: name),
    proc () {.closure.} = body))

template check*(condition: untyped) =
  if not condition:
    raise newException(ValueError, "check failed: " & astToStr(condition))

proc runLegacyTests*() =
  ## `--list` prints every name; any other argument is a test filter that
  ## must equal a name, so `--entrypoint=...` and `--run-exact=...` select
  ## nothing and the program exits 0.
  let args = commandLineParams()
  if "--list" in args:
    for t in legacyTests:
      echo t.name
    quit 0
  var failed = false
  for t in legacyTests:
    if args.len > 0 and t.name notin args:
      continue
    try:
      t.body()
      echo "[OK] ", t.name
    except CatchableError:
      echo "[FAILED] ", t.name
      failed = true
  quit(if failed: 1 else: 0)
"""
  LegacySource = """
when false:
  # Read by ct test's import scan, never compiled: the binary is built
  # against the stand-in below, which has no tests entry.
  import std/unittest
import legacy_unittest

suite "math":
  test "add":
    echo "CSM14CT legacy math::add"
    check 1 + 1 == 2

  test "mul":
    echo "CSM14CT legacy math::mul"
    check 2 * 2 == 5

runLegacyTests()
"""
  PlainSource = """
import std/unittest

suite "plain":
  test "passes":
    echo "CSM14CT plain::passes"
    check 1 + 1 == 2

  test "fails":
    echo "CSM14CT plain::fails"
    check 2 * 2 == 5

  test "skips":
    echo "CSM14CT plain::skips"
    skip()

test "loose plain":
  echo "CSM14CT loose plain"
"""
  NothingSource = """
import std/strutils

doAssert "a".toUpperAscii == "A"
"""
  BrokenSource = """
import ct_test_unittest_parallel

suite "broken":
  test "does not compile":
    check undeclaredInThisFixture == 1
"""

proc repoRoot(): string =
  currentSourcePath().parentDir.parentDir.parentDir

proc requireSource(envVar, sibling, probeFile, needle, what: string): string =
  ## The source directory named by `envVar`, else the workspace sibling,
  ## refused with the remedy when it is missing or predates `needle`.
  result = getEnv(envVar)
  if result.len == 0:
    result = repoRoot().parentDir / sibling
  let probe = result / probeFile
  if not fileExists(probe):
    raise newException(IOError, "this suite needs " & what & ": set " &
      envVar & " to its source directory or check it out at " &
      repoRoot().parentDir / sibling & " (looked for " & probe & ")")
  if needle notin readFile(probe):
    raise newException(IOError, probe & " predates " & what & " (it has " &
      "no " & needle & "); update that checkout, or point " & envVar &
      " at a newer one")

proc entrypointsSrc(): string =
  requireSource("ENTRYPOINTS_SRC", "nim-entrypoints/src",
    "entrypoints/tests.nim", "run-exact",
    "nim-entrypoints with --run-exact")

proc shimSrc(): string =
  requireSource("CT_TEST_UNITTEST_PARALLEL_SRC",
    "reprobuild/libs/ct_test_unittest_parallel/src",
    "ct_test_unittest_parallel.nim", "--run-exact",
    "ct_test_unittest_parallel with the tests entry")

proc nimStringLiteral(value: string): string =
  ## `value` as a Nim string literal, for the fixture's config.nims.
  result = "\""
  for ch in value:
    if ch in {'"', '\\'}:
      result.add '\\'
    result.add ch
  result.add '"'

proc writeFixture(): string =
  ## A fresh project directory holding the sources under `tests/`.
  ## The prerequisites are resolved first, so a missing one leaves nothing
  ## behind.
  let
    entrypoints = entrypointsSrc()
    shim = shimSrc()
  result = createTempDir("ct-cs-m14-entry-", "")
  writeFile(result / "config.nims",
    "switch(\"path\", " & nimStringLiteral(entrypoints) & ")\n" &
    "switch(\"path\", " & nimStringLiteral(shim) & ")\n")
  createDir(result / "tests")
  writeFile(result / "tests" / "test_shim.nim", ShimSource)
  writeFile(result / "tests" / "test_entry.nim", EntrySource)
  writeFile(result / "tests" / "legacy_unittest.nim", LegacyFramework)
  writeFile(result / "tests" / "test_legacy.nim", LegacySource)
  writeFile(result / "tests" / "test_plain.nim", PlainSource)
  writeFile(result / "tests" / "test_nothing.nim", NothingSource)
  writeFile(result / "tests" / "test_broken.nim", BrokenSource)

proc lineOf(source, needle: string): int =
  ## 1-based line of the first line of `source` containing `needle`.
  var index = 0
  for line in source.splitLines:
    inc index
    if needle in line:
      return index
  raise newException(ValueError, "fixture has no line with " & needle)

proc binaryList(root, file: string): seq[string] =
  ## What the binary ct test built for `file` prints for
  ## `--entrypoint=tests --list`, read straight from the binary.
  let binary = binaryPathFor(root / file)
  require fileExists(binary)
  let listing = execCaptured(listArgv(binary), cwd = root)
  check listing.exitCode == 0
  listing.stdout.strip.splitLines

requireForkUnittest()
let root = writeFixture()

suite "ct test collects Nim tests through the tests entry (CS-M14)":

  test "discover on a source returns the names the built binary lists":
    require findExe("nim").len > 0

    let shim = discoverFile(root, "tests/test_shim.nim")
    check discoverExitCode(shim) == 0
    let shimItems = shim.itemsOf("tests/test_shim.nim")
    check shimItems.mapIt(it.selector) == binaryList(root, "tests/test_shim.nim")
    check shimItems.mapIt(it.selector) == @["math::add", "math::mul", "loose"]
    for item in shimItems:
      check item.kind == tikCase
      check TestsEntryTag in item.tags
      check NotRunnableTag notin item.tags
      check item.location.source == lskFramework
    check shimItems.idOf("math::add").len > 0
    check shimItems[0].range.startLine == lineOf(ShimSource, "test \"add\"")
    check shimItems[2].range.startLine == lineOf(ShimSource, "test \"loose\"")
    check shim.catalogs.allIt(it.validateCatalog.valid)

    let entry = discoverFile(root, "tests/test_entry.nim")
    check discoverExitCode(entry) == 0
    let entryItems = entry.itemsOf("tests/test_entry.nim")
    check entryItems.mapIt(it.selector) == binaryList(root, "tests/test_entry.nim")
    check entryItems.mapIt(it.selector) == @["alpha", "beta"]
    check entryItems[1].range.startLine == lineOf(EntrySource, "testCase \"beta\"")
    check entryItems.allIt(TestsEntryTag in it.tags and
      NotRunnableTag notin it.tags)

  test "a plain std/unittest source is listed per test by its own binary":
    let plain = discoverFile(root, "tests/test_plain.nim")
    check discoverExitCode(plain) == 0
    let items = plain.itemsOf("tests/test_plain.nim")
    check items.mapIt(it.selector) == binaryList(root, "tests/test_plain.nim")
    check items.mapIt(it.selector) ==
      @["plain::passes", "plain::fails", "plain::skips", "loose plain"]
    for item in items:
      check item.kind == tikCase
      check TestsEntryTag in item.tags
      check NotRunnableTag notin item.tags
    check items[2].range.startLine == lineOf(PlainSource, "test \"skips\"")
    check items[3].range.startLine ==
      lineOf(PlainSource, "test \"loose plain\"")
    # The binary's own probe answer, which is what admitted it.
    let probe = execCaptured(entryListArgv(
      binaryPathFor(root / "tests/test_plain.nim")), cwd = root)
    check probe.exitCode == 0
    check entryListHasTests(probe.stdout)

  test "discover on the project lists through the entry and falls back for the rest":
    let response = discoverWorkspace(root)
    check discoverExitCode(response) == 0
    check response.itemsOf("tests/test_shim.nim").mapIt(it.selector) ==
      @["math::add", "math::mul", "loose"]
    check response.itemsOf("tests/test_entry.nim").mapIt(it.selector) ==
      @["alpha", "beta"]
    check response.itemsOf("tests/test_plain.nim").mapIt(it.selector) ==
      @["plain::passes", "plain::fails", "plain::skips", "loose plain"]
    # The fallbacks: found by the lexical scan, every item not runnable.
    for file in ["tests/test_legacy.nim", "tests/test_broken.nim"]:
      let items = response.itemsOf(file)
      check items.len > 0
      check items.allIt(NotRunnableTag in it.tags and
        TestsEntryTag notin it.tags)
    let text = response.messages
    check "its binary has no tests entry" in text
    check "`nim c` of it exited" in text
    # Imports nothing that answers the entry: never built, and no tests.
    check response.itemsOf("tests/test_nothing.nim").len == 0
    check not fileExists(binaryPathFor(root / "tests/test_nothing.nim"))

  test "negative control: a binary without the entry lists, then passes vacuously":
    # Built by the discovery above; its own answers show the trap the probe
    # avoids: it lists its tests, and runs nothing for a failing one.
    let binary = binaryPathFor(root / "tests/test_legacy.nim")
    require fileExists(binary)
    check binaryList(root, "tests/test_legacy.nim") ==
      @["math::add", "math::mul"]
    let vacuous = execCaptured(runExactArgv(binary, "math::mul"), cwd = root)
    check vacuous.exitCode == 0
    check "CSM14CT legacy math::mul" notin vacuous.output
    # Run without arguments it does run the failing test, so the binary is
    # not merely inert.
    let whole = execCaptured(@[binary], cwd = root)
    check whole.exitCode == 1
    check "CSM14CT legacy math::mul" in whole.output
    let probe = execCaptured(entryListArgv(binary), cwd = root)
    check probe.exitCode == 0
    check not entryListHasTests(probe.stdout)

  test "run runs one test by name, and only that test":
    # Per file: the legacy fixture has a lexed `math::add` too.
    let response = discoverWorkspace(root)
    let items = response.itemsOf("tests/test_shim.nim") &
      response.itemsOf("tests/test_entry.nim")
    let add = runIds(root, @[items.idOf("math::add")], "add")
    check add.code == ExitRunPassed
    check add.summary["executed"].getInt == 1
    check add.summary["passed"].getInt == 1
    require add.finished.len == 1
    check add.finished[0]["testId"].getStr == items.idOf("math::add")
    check add.finished[0]["status"].getStr == "passed"
    check "CSM14CT math::add" in add.output
    check "CSM14CT math::mul" notin add.output
    check "CSM14CT loose" notin add.output

    let alpha = runIds(root, @[items.idOf("alpha")], "alpha")
    check alpha.code == ExitRunPassed
    check alpha.summary["executed"].getInt == 1
    check "CSM14CT alpha" in alpha.output
    check "CSM14CT beta" notin alpha.output
    check "CSM14CT main" notin alpha.output

  test "a failing test fails the run":
    let response = discoverWorkspace(root)
    let items = response.itemsOf("tests/test_shim.nim") &
      response.itemsOf("tests/test_entry.nim")
    let mul = runIds(root, @[items.idOf("math::mul")], "mul")
    check mul.code == ExitTestsFailed
    check mul.summary["failed"].getInt == 1
    check mul.summary["passed"].getInt == 0
    require mul.finished.len == 1
    check mul.finished[0]["status"].getStr == "failed"
    check "CSM14CT math::mul" in mul.output

    let beta = runIds(root, @[items.idOf("beta")], "beta")
    check beta.code == ExitTestsFailed
    check beta.summary["failed"].getInt == 1
    check "CSM14CT beta" in beta.output
    check "CSM14CT alpha" notin beta.output

  test "plain std/unittest: each test runs alone, and a skip is a skip":
    let items = discoverWorkspace(root).itemsOf("tests/test_plain.nim")
    const markers = ["CSM14CT plain::passes", "CSM14CT plain::fails",
      "CSM14CT plain::skips", "CSM14CT loose plain"]
    proc onlyMarker(run: RunResult; wanted: string): bool =
      ## The run printed `wanted` and no other test's marker.
      result = wanted in run.output
      for marker in markers:
        if marker != wanted and marker in run.output:
          return false

    let passes = runIds(root, @[items.idOf("plain::passes")], "plain-passes")
    check passes.code == ExitRunPassed
    check passes.summary["executed"].getInt == 1
    check passes.summary["passed"].getInt == 1
    require passes.finished.len == 1
    check passes.finished[0]["status"].getStr == "passed"
    check passes.onlyMarker("CSM14CT plain::passes")

    let loose = runIds(root, @[items.idOf("loose plain")], "plain-loose")
    check loose.code == ExitRunPassed
    check loose.summary["passed"].getInt == 1
    check loose.onlyMarker("CSM14CT loose plain")

    let fails = runIds(root, @[items.idOf("plain::fails")], "plain-fails")
    check fails.code == ExitTestsFailed
    check fails.summary["executed"].getInt == 1
    check fails.summary["failed"].getInt == 1
    check fails.summary["passed"].getInt == 0
    require fails.finished.len == 1
    check fails.finished[0]["status"].getStr == "failed"
    check fails.onlyMarker("CSM14CT plain::fails")

    # The test ran (its marker is there) and called `skip`: skipped, never
    # passed, and so not executed either (run_orchestration counts a skip as
    # no evidence), which leaves the run with nothing executed.
    let skips = runIds(root, @[items.idOf("plain::skips")], "plain-skips")
    check skips.summary["skipped"].getInt == 1
    check skips.summary["passed"].getInt == 0
    check skips.summary["failed"].getInt == 0
    check skips.summary["executed"].getInt == 0
    check skips.code == ExitNothingExecuted
    require skips.finished.len == 1
    check skips.finished[0]["status"].getStr == "skipped"
    check skips.onlyMarker("CSM14CT plain::skips")

    # All four together: the failing one fails only itself.
    let together = runIds(root, items.mapIt(it.id), "plain-all")
    check together.code == ExitTestsFailed
    check together.summary["executed"].getInt == 3
    check together.summary["passed"].getInt == 2
    check together.summary["failed"].getInt == 1
    check together.summary["skipped"].getInt == 1
    var statuses: seq[(string, string)] = @[]
    for event in together.finished:
      statuses.add (event["testId"].getStr, event["status"].getStr)
    check (items.idOf("plain::passes"), "passed") in statuses
    check (items.idOf("loose plain"), "passed") in statuses
    check (items.idOf("plain::fails"), "failed") in statuses
    check (items.idOf("plain::skips"), "skipped") in statuses

  test "the result file refines an exit 0 and never overrides the exit code":
    check parseEntryResult("""{"status":"PASS","duration_ms":1}""").kind ==
      erkPass
    check parseEntryResult("""{"status":"FAIL"}""").kind == erkFail
    let skipped = parseEntryResult(
      """{"status":"SKIP","skipReason":"no network"}""")
    check skipped.kind == erkSkip
    check skipped.skipReason == "no network"
    for malformed in ["", "not json", "[]", """{"status":3}""",
                      """{"status":"MAYBE"}""", """{"duration_ms":1}"""]:
      let parsed = parseEntryResult(malformed)
      check parsed.kind == erkMalformed
      check parsed.problem.len > 0

    check entryOutcome(0, EntryResult(kind: erkAbsent)) == (tsPassed, "")
    check entryOutcome(1, EntryResult(kind: erkAbsent)) == (tsFailed, "")
    check entryOutcome(0, EntryResult(kind: erkPass)) == (tsPassed, "")
    check entryOutcome(1, EntryResult(kind: erkFail)) == (tsFailed, "")
    check entryOutcome(0, EntryResult(kind: erkSkip)) == (tsSkipped, "")
    # Contradictions and an unreadable file: the exit code stands, noted.
    for (code, reported, expected) in [
        (1, EntryResult(kind: erkSkip), tsFailed),
        (1, EntryResult(kind: erkPass), tsFailed),
        (0, EntryResult(kind: erkFail), tsPassed),
        (0, EntryResult(kind: erkMalformed, problem: "x"), tsPassed),
        (-1, EntryResult(kind: erkMalformed, problem: "x"), tsFailed)]:
      let (status, note) = entryOutcome(code, reported)
      check status == expected
      check note.len > 0

  test "the whole project: listed tests run one by one, the rest are refused":
    let scratch = root / ".run-whole"
    createDir(scratch)
    let code = runCtTest(@["test", "run", "--workspace", root,
      "--threads", "2", "--no-certificate",
      "--summary", scratch / "summary.json"],
      newDefaultProviderRegistry(), newDiscoveryCache())
    let summary = parseJson(readFile(scratch / "summary.json"))
    check code == ExitTestsFailed
    # shim 3 + entry 2 + plain 3 run (the plain skip is not executed).
    check summary["executed"].getInt == 8
    check summary["passed"].getInt == 5
    check summary["failed"].getInt == 3
    check summary["skipped"].getInt == 1
    check summary["unrunnable"].getInt ==
      discoverWorkspace(root).nimItems.countIt(NotRunnableTag in it.tags)

  test "negative control: tests without the entry are refused, never passed":
    let items = discoverWorkspace(root).nimItems
    let legacy = items.filterIt(it.file == "tests/test_legacy.nim")
    let mulId = legacy.filterIt(it.name == "mul")[0].id
    let refused = runIds(root, @[mulId], "refused-mul")
    check refused.code == ExitNothingExecuted
    check refused.summary["executed"].getInt == 0
    check refused.summary["passed"].getInt == 0
    check refused.summary["unrunnable"].getInt == 1
    check refused.finished.len == 0

    let broken = items.filterIt(it.file == "tests/test_broken.nim")
    let others = runIds(root, broken.filterIt(
      it.kind == tikCase).mapIt(it.id), "refused-others")
    check others.code == ExitNothingExecuted
    check others.summary["executed"].getInt == 0
    check others.summary["unrunnable"].getInt == 1

removeDir(root)
