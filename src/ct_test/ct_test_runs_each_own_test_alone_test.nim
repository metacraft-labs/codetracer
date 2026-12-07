## Every test of this repository's own `std/unittest` files stands alone, so
## `ct test`, which runs each test in a process of its own through the tests
## entry, reports each test's true outcome.
##
## Many of these files count their assertions (`ck` increments a module-level
## counter) and compare the count with a declared number. That comparison is
## true only of a run of every test. Written as a `test` of its own, it was
## listed by the binary and run alone by `ct test`, saw a count of zero and
## failed although nothing was wrong. The tally is now a whole-run check,
## `whenEveryTestRan` (`src/common/assertion_tally.nim`), which runs after the
## last test and only when the run executed every test.
##
## WHAT IS CHECKED
##
##   * `ct test` lists `src/ct/ui_selection_test.nim` (its tests ending in a
##     tally) and runs every listed test, each alone: every one passes, and no
##     tally is among them.
##   * No `test` in a `std/unittest` file under `src/` reads a counter that a
##     counting template increments, except to reset it or to check it is
##     zero: reading it is reading what OTHER tests counted. A planted source
##     of each shape shows the scan finds the tally and passes the whole-run
##     check.
##   * `whenEveryTestRan`, over the fixture program
##     `fixtures/assertion_tally/tally_program.nim`: a wrong count fails the
##     whole run (exit 1, `[FAILED] the count`), with or without the tests
##     entry's `--entrypoint=tests`; each test run alone passes and prints no
##     count; an earlier failing test keeps the exit code 1 when the count is
##     right; a filtered run does not apply the tally; compiled for a
##     browser, where no exit code can be set, a wrong count is still named
##     by a `[FAILED]` line.
##
## WHY A FIXTURE: the tally's failure direction can only be shown with a
## count that is wrong on purpose, which no real suite may carry. The fixture
## is a two-test program compiled from one source with defines, so each case
## differs from the others in exactly one setting. No mocks: every case builds
## and runs a real binary through the dev shell's `nim`.
##
## PREREQUISITE -- supplied, never waived: `nim` on PATH is the codetracer
## Nim fork from 4fda9ccd on (`requireForkUnittest` fails with the remedy),
## and `node` is on PATH (the dev shell has both).

import std/[json, os, sequtils, strutils, tempfiles, unittest]

import process_exec
import run_orchestration
import nim_entry_test_support
import frameworks/nim_tests_entry

const
  UiSelectionFile = "src/ct/ui_selection_test.nim"
  FixtureFile = "src/ct_test/fixtures/assertion_tally/tally_program.nim"

proc repoRoot(): string =
  currentSourcePath().parentDir.parentDir.parentDir

# ---------------------------------------------------------------------------
# The source scan
# ---------------------------------------------------------------------------

type CrossTestRead* = object
  testLine*: int   ## 1-based line of the `test` header
  readLine*: int   ## 1-based line of the read
  text*: string

proc indentOf(line: string): int =
  line.len - line.strip(trailing = false).len

proc isCodeLine(line: string): bool =
  let s = line.strip
  s.len > 0 and not s.startsWith("#")

const IdentChars = {'a'..'z', 'A'..'Z', '0'..'9', '_'}

proc identAt(s: string; start: int): string =
  ## The identifier starting at `start`, or "".
  var i = start
  while i < s.len and s[i] in IdentChars:
    inc i
  s[start ..< i]

proc hasWord(s, word: string): bool =
  ## Whether `word` occurs in `s` as a whole identifier.
  var at = s.find(word)
  while at >= 0:
    let before = at == 0 or s[at - 1] notin IdentChars
    let after = at + word.len >= s.len or s[at + word.len] notin IdentChars
    if before and after:
      return true
    at = s.find(word, at + 1)

proc topLevelBlocks(lines: seq[string]; keywords: openArray[string]):
    seq[tuple[name: string; body: seq[string]]] =
  ## Every top-level `<keyword> <name>` block (a template or proc), with its
  ## indented body.
  for i, line in lines:
    for keyword in keywords:
      if line.startsWith(keyword & " "):
        var name = line[keyword.len + 1 .. ^1].strip(trailing = false)
        name = identAt(name.strip(chars = {'`'}, trailing = false), 0)
        if name.len == 0:
          continue
        var body: seq[string] = @[]
        var j = i + 1
        while j < lines.len and (not isCodeLine(lines[j]) or
            indentOf(lines[j]) > 0):
          body.add lines[j]
          inc j
        result.add (name, body)

proc incrementedNames(line: string): seq[string] =
  ## The names `line` increments: `inc X`, `inc(X)` or `X += n`.
  var at = line.find("inc")
  while at >= 0:
    if at == 0 or line[at - 1] notin IdentChars:
      var i = at + 3
      if i < line.len and line[i] in {' ', '('}:
        while i < line.len and line[i] in {' ', '('}:
          inc i
        let name = identAt(line, i)
        if name.len > 0:
          result.add name
    at = line.find("inc", at + 1)
  at = line.find("+=")
  if at > 0:
    var i = at - 1
    while i >= 0 and line[i] == ' ':
      dec i
    var b = i
    while b >= 0 and line[b] in IdentChars:
      dec b
    if b < i:
      result.add line[b + 1 .. i]

proc resets(statement, counter: string): bool =
  ## `counter = 0`, and not `counter == 0`.
  let squeezed = statement.replace(" ", "")
  squeezed.startsWith(counter & "=0") and
    (squeezed.len == counter.len + 2 or squeezed[counter.len + 2] notin IdentChars)

proc checksZero(statement, counter: string): bool =
  ## Whether `statement` compares `counter` with zero (`counter == 0`).
  var at = statement.find(counter)
  while at >= 0:
    var i = at + counter.len
    if (at == 0 or statement[at - 1] notin IdentChars) and
        (i >= statement.len or statement[i] notin IdentChars):
      while i < statement.len and statement[i] == ' ':
        inc i
      if statement.continuesWith("==", i):
        i += 2
        while i < statement.len and statement[i] == ' ':
          inc i
        if statement.continuesWith("0", i) and (i + 1 >= statement.len or
            statement[i + 1] notin IdentChars):
          return true
    at = statement.find(counter, at + 1)

proc crossTestReads*(source: string): seq[CrossTestRead] =
  ## The `test` blocks of `source` that read a tally other tests filled.
  ##
  ## A tally counter is a module-level `var` that a top-level counting
  ## template increments (`inc X`, `inc(X)`, `X += n`). A test reads it
  ## across tests when its body mentions it other than to increment it or to
  ## check it is zero, unless the test first resets it (`X = 0`, or a call
  ## of a template or proc whose body does). Only files with two tests or
  ## more, using `std/unittest`'s `test` (a file defining its own `test`
  ## template has no tests entry), are read. Triple-quoted string literals
  ## are skipped.
  if not source.hasWord("unittest"):
    return
  # Lines inside a triple-quoted string literal are data, not code (this
  # file's own planted sources are such literals), so they are blanked.
  var lines = source.splitLines
  var inLiteral = false
  for i in 0 ..< lines.len:
    let opens = lines[i].count("\"\"\"")
    if inLiteral or opens > 0:
      let wasIn = inLiteral
      if opens mod 2 == 1: inLiteral = not inLiteral
      if wasIn or opens > 0: lines[i] = ""
  for line in lines:
    if line.startsWith("template test") and
        identAt(line, "template ".len) == "test":
      return
  var counters: seq[string] = @[]
  for (_, body) in topLevelBlocks(lines, ["template"]):
    for line in body:
      for name in incrementedNames(line):
        if name notin counters and lines.anyIt(it.startsWith("var ") and
            identAt(it, 4) == name):
          counters.add name
  if counters.len == 0:
    return
  var resetters: seq[string] = @[]
  for (name, body) in topLevelBlocks(lines, ["template", "proc"]):
    for line in body:
      for counter in counters:
        if resets(line.strip, counter):
          resetters.add name
  var tests: seq[int] = @[]
  for i, line in lines:
    let s = line.strip
    if s.startsWith("test ") or s.startsWith("test\""):
      tests.add i
  if tests.len < 2:
    return
  for t in tests:
    let ti = indentOf(lines[t])
    var j = t + 1
    block scan:
      while j < lines.len and (not isCodeLine(lines[j]) or
          indentOf(lines[j]) > ti):
        let s = lines[j].strip
        if isCodeLine(lines[j]):
          let called = identAt(s, 0)
          if counters.anyIt(resets(s, it)) or (called in resetters and
              s[called.len .. ^1].startsWith("()")):
            break scan
          # Incrementing it (`inc X`, `X += n`) counts this test's own
          # checks; only reading it reads what other tests counted.
          if counters.anyIt(s.hasWord(it) and not checksZero(s, it) and
              it notin incrementedNames(s)):
            result.add CrossTestRead(testLine: t + 1, readLine: j + 1,
              text: s)
            break scan
        inc j

proc trackedTestSources(root: string): seq[string] =
  let listed = execCaptured(@["git", "-C", root, "ls-files", "--", "src"])
  doAssert listed.exitCode == 0, listed.output
  for path in listed.stdout.splitLines:
    if path.endsWith(".nim"):
      result.add path

# ---------------------------------------------------------------------------
# The fixture program
# ---------------------------------------------------------------------------

proc buildFixture(root, scratch, name: string; defines: seq[string]): string =
  result = scratch / name
  var argv = @[findExe("nim"), "c", "--hints:off", "--warnings:off",
    "--nimcache:" & scratch / ("nimcache-" & name), "-o:" & result]
  for d in defines:
    argv.add "-d:" & d
  argv.add root / FixtureFile
  let built = execCaptured(argv, cwd = root)
  doAssert built.exitCode == 0, "building the fixture failed:\n" & built.output

proc buildFixtureJs(root, scratch, name: string; defines: seq[string]): string =
  ## The fixture compiled for a browser: `nim js` without `-d:nodejs`.
  result = scratch / (name & ".js")
  var argv = @[findExe("nim"), "js", "--hints:off", "--warnings:off",
    "--nimcache:" & scratch / ("nimcache-" & name), "-o:" & result]
  for d in defines:
    argv.add "-d:" & d
  argv.add root / FixtureFile
  let built = execCaptured(argv, cwd = root)
  doAssert built.exitCode == 0, "building the fixture for a browser failed:\n" &
    built.output

proc run(binary: string; args: seq[string] = @[]): CapturedRun =
  execCaptured(@[binary] & args)

requireForkUnittest()
let
  root = repoRoot()
  scratch = createTempDir("ct-own-alone-", "")
  savedHome = getEnv("CODETRACER_HOME")
  hadHome = existsEnv("CODETRACER_HOME")
putEnv("CODETRACER_HOME", scratch / "home")

suite "ct test runs each of this repository's own tests alone":

  test "every test of ui_selection_test passes alone, and none is a tally":
    let response = discoverFile(root, UiSelectionFile)
    let items = response.itemsOf(UiSelectionFile)
    if items.len == 0:
      echo response.messages
    require items.len > 30
    for item in items:
      check "assertion count" notin item.selector
    let run = runIds(root, items.mapIt(it.id), "ui-selection",
      file = UiSelectionFile, scratchRoot = scratch)
    check run.summary["executed"].getInt == items.len
    check run.summary["passed"].getInt == items.len
    for finished in run.finished:
      if finished["status"].getStr != "passed":
        checkpoint(finished["testId"].getStr & ": " &
          finished["status"].getStr)
    check run.code == ExitRunPassed
    if run.code != ExitRunPassed:
      echo run.output

suite "no test reads a tally other tests filled":

  test "the scan finds a tally test and passes the whole-run check":
    let tallyTest = """
import std/unittest
var countedAssertions = 0
template ck(c: untyped) =
  inc countedAssertions
  check c
suite "s":
  test "a":
    ck true
  test "assertion count":
    check countedAssertions == 1
"""
    let found = crossTestReads(tallyTest)
    check found.len == 1
    if found.len == 1:
      check found[0].testLine == 9
      check found[0].text == "check countedAssertions == 1"
    # The same tally as a whole-run check, outside every test.
    check crossTestReads(tallyTest.replace(
      "  test \"assertion count\":\n    check",
      "whenEveryTestRan \"assertion count\":\n  check")).len == 0
    # A test that resets the counter first, or calls a template that does,
    # counts only its own checks; one that checks it is zero reads nothing
    # another test counted that it needs.
    check crossTestReads(tallyTest.replace(
      "    check countedAssertions == 1",
      "    countedAssertions = 0\n    ck true\n    check countedAssertions == 1"
      )).len == 0
    check crossTestReads(tallyTest.replace(
      "    check countedAssertions == 1",
      "    check countedAssertions == 0")).len == 0
    # The same source quoted as a string literal (this file plants its
    # sources that way) is data, and is not read as a tally.
    check crossTestReads("const planted = \"\"\"\n" & tallyTest &
      "\"\"\"\n").len == 0
    # A test that adds to the counter itself (`X += n`) reads nothing.
    check crossTestReads(tallyTest.replace(
      "    check countedAssertions == 1",
      "    countedAssertions += 3")).len == 0
    # A file with its own `test` template has no tests entry to run it by.
    check crossTestReads(tallyTest & "\ntemplate test(n, b: untyped) = b\n"
      ).len == 0

  test "no std/unittest file under src/ has one":
    let sources = trackedTestSources(root)
    require sources.len > 1000
    var scanned = 0
    for path in sources:
      let source = readFile(root / path)
      if "unittest" in source:
        inc scanned
      for read in crossTestReads(source):
        checkpoint(path & ":" & $read.readLine & " (test at line " &
          $read.testLine & "): " & read.text)
        fail()
    # The scan read the suites it is about, not an empty tree.
    check scanned > 500
    check crossTestReads(readFile(root / "src/ct/ui_selection_test.nim")
      ).len == 0

suite "whenEveryTestRan":

  let
    right = buildFixture(root, scratch, "right", @[])
    wrong = buildFixture(root, scratch, "wrong", @["ExpectedChecks=4"])
    failing = buildFixture(root, scratch, "failing", @["failTwo"])

  test "a right count passes a whole run and prints it":
    for args in [newSeq[string](), @["--entrypoint=tests"]]:
      let r = run(right, args)
      check r.exitCode == 0
      check "CHECKS: 3" in r.output
      check "[FAILED]" notin r.output

  test "a wrong count fails a whole run, by name":
    for args in [newSeq[string](), @["--entrypoint=tests"],
        @["--entrypoint", "tests"], @["--entrypoint=main"]]:
      let r = run(wrong, args)
      checkpoint($args & ":\n" & r.output)
      check r.exitCode == 1
      check "CHECKS: 3" in r.output
      check "  [FAILED] the count" in r.output

  test "the tally is no test: each test alone passes and prints no count":
    let listing = run(wrong, @["--entrypoint=tests", "--list"])
    check listing.exitCode == 0
    check listing.stdout.strip.splitLines == @["s::one", "s::two"]
    for name in ["s::one", "s::two"]:
      let r = run(wrong, runExactArgv(wrong, name)[1 .. ^1])
      checkpoint(name & ":\n" & r.output)
      check r.exitCode == 0
      check "CHECKS:" notin r.output

  test "a filtered run does not apply the tally":
    let r = run(wrong, @["s::one"])
    check r.exitCode == 0
    check "CHECKS:" notin r.output

  test "an earlier failing test keeps the run failed":
    let r = run(failing)
    check r.exitCode == 1
    check "[FAILED] two" in r.output
    check "CHECKS: 3" in r.output
    check "[FAILED] the count" notin r.output

  test "a browser target, which has no exit code, still names the failure":
    # Compiled for the browser (`nim js` without `-d:nodejs`) a program
    # cannot set its exit code, so its runners (`jsdom-run.mjs`,
    # `chromium-run.mjs`) and the lane read the `[FAILED]` line instead.
    # Run here under a bare `node`: the fixture touches no DOM.
    require findExe("node").len > 0
    for (name, defines, failsTally) in [("browser-right", newSeq[string](), false),
        ("browser-wrong", @["ExpectedChecks=4"], true)]:
      let js = buildFixtureJs(root, scratch, name, defines)
      let r = execCaptured(@[findExe("node"), js])
      checkpoint(name & ":\n" & r.output)
      check "CHECKS: 3" in r.output
      check ("  [FAILED] the count" in r.output) == failsTally

if hadHome: putEnv("CODETRACER_HOME", savedHome)
else: delEnv("CODETRACER_HOME")
removeDir(scratch)
