## `ct test` collects one of this repository's OWN test files per test through
## the tests entry: `src/common/window_policy_test.nim`, a plain
## `std/unittest` suite (three suites, no GUI, no network, no sibling
## repository, nothing but the standard library and the repository's shipped
## `config/default_config.yaml`). Built with the dev shell's `nim`, the
## codetracer Nim fork, its `std/unittest` answers the entry itself, so
## `ct test` lists the binary's tests and runs each by name
## (`frameworks/nim_tests_entry.nim`).
##
## WHAT IS CHECKED
##
##   * `ct test discover --file src/common/window_policy_test.nim` over this
##     repository lists exactly the tests the source declares (read here from
##     the source by a line scan that shares nothing with the provider's
##     lexer), in declaration order, named `<suite>::<test>`, each listed by
##     the binary (`TestsEntryTag`) and runnable.
##   * `ct test run --file ... --partition` with one of those ids runs that
##     one test, which passes, and no other: the std/unittest console
##     formatter's `[OK] <test>` line names it and no other test.
##
## WHY THE CLI AND NOT THE PROVIDER: `runCtTest` is what `ct test` and
## `ct-test` call, so this covers the argument parsing, discovery,
## partition and summary on the way to the provider, as
## `cs_m14_ct_test_collects_through_entry_test.nim` does. Both commands
## pass `--file`, so discovery is limited to the one source: a discovery of
## the whole repository would build every test file in it.
##
## The build cache goes to a scratch `CODETRACER_HOME`, and the run's
## partition, summary and events to a scratch directory, so nothing is written
## into the repository. No mocks.
##
## PREREQUISITE -- supplied, never waived: `nim` on PATH is the codetracer
## Nim fork from 4fda9ccd on (`requireForkUnittest` fails with the remedy).

import std/[json, os, sequtils, strutils, tempfiles, unittest]

import contracts
import discovery
import process_exec
import run_orchestration
import nim_entry_test_support
import frameworks/nim_tests_entry

const TestFile = "src/common/window_policy_test.nim"

proc repoRoot(): string =
  currentSourcePath().parentDir.parentDir.parentDir

proc declaredTests(source: string): seq[string] =
  ## The names `source` declares, `<suite>::<test>` or `<test>`, in order:
  ## a top-level `suite "<name>":` opens a suite, an indented `test
  ## "<name>":` is a test of it, a top-level one is a test of none. Enough
  ## for the file this suite reads, which uses no other form.
  var suite = ""
  for line in source.splitLines:
    let stripped = line.strip(trailing = false)
    let topLevel = stripped.len == line.len
    if topLevel and stripped.startsWith("suite \"") and
        stripped.endsWith("\":"):
      suite = stripped["suite \"".len ..< stripped.len - 2]
    elif stripped.startsWith("test \"") and stripped.endsWith("\":"):
      let name = stripped["test \"".len ..< stripped.len - 2]
      if topLevel:
        suite = ""
        result.add name
      else:
        result.add (if suite.len > 0: suite & "::" & name else: name)
    elif topLevel and stripped.len > 0 and not stripped.startsWith("#"):
      suite = ""

requireForkUnittest()
let
  root = repoRoot()
  scratch = createTempDir("ct-own-unittest-", "")
  savedHome = getEnv("CODETRACER_HOME")
  hadHome = existsEnv("CODETRACER_HOME")
putEnv("CODETRACER_HOME", scratch / "home")

suite "ct test collects this repository's own std/unittest tests":

  test "the listed names are the tests the source declares":
    let expected = declaredTests(readFile(root / TestFile))
    require expected.len > 1
    let response = discoverFile(root, TestFile)
    check discoverExitCode(response) == 0
    let items = response.itemsOf(TestFile)
    check items.mapIt(it.selector) == expected
    check items.allIt(it.kind == tikCase and TestsEntryTag in it.tags and
      NotRunnableTag notin it.tags)
    if items.len != expected.len:
      echo response.messages
    # The binary ct test built answers the list itself.
    let listing = execCaptured(listArgv(binaryPathFor(root / TestFile)),
      cwd = root)
    check listing.exitCode == 0
    check listing.stdout.strip.splitLines == expected

  test "one test runs by name, passes, and runs alone":
    let expected = declaredTests(readFile(root / TestFile))
    let items = discoverFile(root, TestFile).itemsOf(TestFile)
    require items.len == expected.len
    let chosen = expected[2]
    let run = runIds(root, @[items.idOf(chosen)], "one", file = TestFile,
      scratchRoot = scratch)
    check run.code == ExitRunPassed
    check run.summary["executed"].getInt == 1
    check run.summary["passed"].getInt == 1
    require run.finished.len == 1
    check run.finished[0]["testId"].getStr == items.idOf(chosen)
    check run.finished[0]["status"].getStr == "passed"
    # std/unittest's console formatter prints `[OK] <test>` for each test
    # that ran; only the chosen one may appear.
    let testName = chosen.split("::")[^1]
    check ("[OK] " & testName) in run.output
    for other in expected:
      if other != chosen:
        check ("[OK] " & other.split("::")[^1]) notin run.output

if hadHome: putEnv("CODETRACER_HOME", savedHome)
else: delEnv("CODETRACER_HOME")
removeDir(scratch)
