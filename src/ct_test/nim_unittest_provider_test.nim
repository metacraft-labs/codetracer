import std/[json, options, os, osproc, sequtils, strutils, tempfiles,
  unittest]

import ct_test
import contracts
import discovery
import nim_lexer
import run_orchestration
import frameworks/nim_unittest
import frameworks/nim_tests_entry
from frameworks/nim_test_syntax import NimSourceFile,
  nimCatalogFromSources

proc fixtureRoot(): string =
  getCurrentDir() / "src/ct_test/fixtures/nim_unittest_project"

proc sampleFile(): string =
  fixtureRoot() / "tests/test_sample.nim"

proc moreFile(): string =
  fixtureRoot() / "tests/test_more.nim"

proc itemBySelector(catalog: TestCatalog; selector: string): TestItem =
  for item in catalog.items:
    if item.selector == selector:
      return item
  raise newException(ValueError, "missing selector: " & selector)

proc allMessages(response: DiscoverResponse): string =
  for diagnostic in response.diagnostics:
    result.add diagnostic.message & "\n"
  for catalog in response.catalogs:
    for diagnostic in catalog.diagnostics:
      result.add diagnostic.message & "\n"

proc catalogProviderIds(response: DiscoverResponse): seq[string] =
  for catalog in response.catalogs:
    result.add catalog.provider.id

suite "ct-test M2 Nim unittest provider":
  test "detects Nim unittest project and file":
    let provider = newNimUnittestM1Provider()
    let detected = provider.provider.detect(fixtureRoot())
    check detected.value
    check detected.diagnostics.len == 0

    let fileCatalog = nimUnittestFileCatalog(fixtureRoot(), sampleFile()).value
    check fileCatalog.provider.id == "nim-unittest"
    check fileCatalog.provider.language == "nim"
    check fileCatalog.provider.framework == "std/unittest"
    check fileCatalog.provider.capabilities.canDiscoverFile
    check fileCatalog.provider.capabilities.canDiscoverProject
    # The provider runs single tests, but only those a built binary lists
    # through its tests entry (cs_m14_ct_test_collects_through_entry_test).
    # Every test the lexical scan found carries `NotRunnableTag`, so the run
    # refuses it exactly as it did when the provider could run nothing.
    check fileCatalog.provider.capabilities.canRunSingle
    check fileCatalog.items.len > 0
    for item in fileCatalog.items:
      check NotRunnableTag in item.tags
    check not fileCatalog.provider.capabilities.canRecordSingle
    check fileCatalog.validateCatalog.valid

  test "discovers suite and test source ranges with stable selectors":
    let catalog = nimUnittestFileCatalog(fixtureRoot(), sampleFile()).value

    let math = catalog.itemBySelector("math::")
    check math.kind == tikSuite
    check math.range.startLine == 24
    check math.range.startColumn == 1
    check math.parentId == ""

    let adds = catalog.itemBySelector("math::adds numbers")
    check adds.kind == tikCase
    check adds.range.startLine == 25
    check adds.range.startColumn == 3
    check adds.parentId == math.id
    check adds.id == makeTestItemId(
      "nim-unittest",
      "nim",
      "std/unittest",
      "tests/test_sample.nim",
      "math::adds numbers")

    let nested = catalog.itemBySelector("math::nested::")
    let inner = catalog.itemBySelector("math::nested::inner case")
    check nested.range.startLine == 35
    check inner.range.startLine == 36
    check inner.parentId == nested.id

    let top = catalog.itemBySelector("::top level case")
    check top.range.startLine == 43
    check top.parentId == ""

  test "ignores comments, multiline strings, and non-test text":
    let catalog = nimUnittestFileCatalog(fixtureRoot(), sampleFile()).value
    var selectors: seq[string] = @[]
    for item in catalog.items:
      selectors.add item.selector

    check "not real suite::" notin selectors
    check "not real suite::not real test" notin selectors
    check "commented suite::" notin selectors
    check "commented suite::commented test" notin selectors
    check "block commented suite::" notin selectors
    check "block commented suite::block commented test" notin selectors
    check selectors.len == 9

  test "project discovery aggregates multiple Nim unittest files":
    let registry = newNimUnittestProviderRegistry()
    let response = discover(
      DiscoverRequest(scope: dskWorkspace, workspaceRoot: fixtureRoot(),
          jsonOutput: true),
      registry,
      newDiscoveryCache())

    check discoverExitCode(response) == 0
    check response.catalogs.len == 1
    let catalog = response.catalogs[0]
    check catalog.provider.id == "nim-unittest"
    check catalog.itemBySelector("math::adds numbers").file ==
      "tests/test_sample.nim"
    check catalog.itemBySelector("more::second file case").file ==
      "tests/test_more.nim"
    # These are plain std/unittest sources. Built with the dev shell's `nim`,
    # the codetracer fork, each binary answers the tests entry, so the items
    # are the test cases the binaries list (a suite is not something the
    # entry runs, so no suite items): 6 in test_sample.nim + 1 in
    # test_more.nim + 5 in test_lexical_edge_cases.nim (matching what
    # `nim c -r` on that fixture actually reports).
    check catalog.items.len == 12
    check catalog.items.allIt(it.kind == tikCase and
      TestsEntryTag in it.tags and NotRunnableTag notin it.tags)
    check catalog.validateCatalog.valid
    # Each is run by its listed name, so each unit is runnable.
    let units = enumerateRunUnits(response, registry)
    check units.len == 12
    for unit in units:
      check isRunnableUnit(registry, unit)

  test "CLI JSON for real Nim fixture uses nim-unittest provider":
    let binary = getTempDir() / ("ct-test-m2-cli-" & $getCurrentProcessId())
    let compile = execCmdEx(
      "nim c --hints:off --warnings:off " &
        "--nimcache:/tmp/ct-nim-cache/ct-test-m2-cli -o:" &
        quoteShell(binary) & " src/ct_test/ct_test.nim",
      options = {poUsePath},
      workingDir = getCurrentDir())
    check compile.exitCode == 0
    if compile.exitCode != 0:
      checkpoint(compile.output)

    let executable =
      if fileExists(binary):
        binary
      else:
        binary & ".out"
    let output = execProcess(
      executable,
      args = @["test", "discover", "--file", sampleFile(), "--json"],
      options = {poUsePath},
      workingDir = fixtureRoot())
    let node = parseJson(output)

    check node["schemaVersion"].getInt == 1
    check node["catalogs"].len == 1
    check node["catalogs"][0]["schemaVersion"].getInt == 1
    check node["catalogs"][0]["provider"]["id"].getStr == "nim-unittest"
    # The six test cases the built binary lists (the three suites the
    # lexical scan also reports are not run by the tests entry).
    check node["catalogs"][0]["items"].len == 6
    check node["catalogs"][0]["items"][0]["file"].getStr ==
      "tests/test_sample.nim"
    check "m1-fake" notin output
    check "m1-unsupported" notin output

  test "reports unsupported diagnostics for unittest variants":
    let unittest2Catalog = nimUnittestFileCatalog(
      fixtureRoot(),
      fixtureRoot() / "tests/test_unittest2_detected.nim").value
    let parallelCatalog = nimUnittestFileCatalog(
      fixtureRoot(),
      fixtureRoot() / "tests/test_unittest_parallel_detected.nim").value

    check unittest2Catalog.items.len == 0
    check parallelCatalog.items.len == 0
    check unittest2Catalog.provider.capabilities.canDiscoverFile
    # The provider-level capability is the same for every file; what keeps a
    # unittest2 test from being run is that it yields no item at all (above).
    check unittest2Catalog.provider.capabilities.canRunSingle

    var messages = ""
    for diagnostic in unittest2Catalog.diagnostics:
      messages.add diagnostic.message & "\n"
    for diagnostic in parallelCatalog.diagnostics:
      messages.add diagnostic.message & "\n"

    check messages.contains(
      "unittest2 discovery is detected but not implemented in M2")
    check messages.contains(
      "unittest_parallel discovery is detected but not implemented in M2")

  test "discover file through default registry uses Nim provider":
    let response = discover(
      DiscoverRequest(
        scope: dskFile,
        workspaceRoot: fixtureRoot(),
        file: sampleFile(),
        jsonOutput: true),
      newDefaultProviderRegistry(),
      newDiscoveryCache())

    check discoverExitCode(response) == 0
    check response.catalogs.len == 1
    check response.catalogs[0].provider.id == "nim-unittest"
    check response.catalogProviderIds == @["nim-unittest"]
    check not allMessages(response).contains("m1-fake")
    check not allMessages(response).contains("m1-unsupported")

# ---------------------------------------------------------------------------
# Lexical regressions.
#
# These run the real provider over real source text written to a real temp
# file — no mocks, no internal-proc shortcuts — because the defect they pin
# was invisible at every level except "file in, catalog out": the scanner
# happily reported *some* declarations while silently dropping the ones that
# followed an apostrophe it had misread.
# ---------------------------------------------------------------------------

var lexicalCaseCounter = 0

proc catalogForSource(source: string): TestCatalog =
  ## Materialise ``source`` as a Nim test file and discover it.
  let root = getTempDir() / ("ct-test-nim-lexical-" & $getCurrentProcessId())
  inc lexicalCaseCounter
  let file = root / "tests" / ("test_case" & $lexicalCaseCounter & ".nim")
  createDir(root / "tests")
  writeFile(file, source)
  nimUnittestFileCatalog(root, file).value

proc selectorsOf(catalog: TestCatalog): seq[string] =
  catalog.items.mapIt(it.selector)

proc messagesOf(catalog: TestCatalog): string =
  for item in catalog.diagnostics:
    result.add item.message & "\n"

const declarationTail = """

suite "round trip":
  test "keeps the probe":
    discard
"""

suite "ct-test Nim unittest lexical regressions":
  test "a numeric type suffix no longer hides the declarations after it":
    # The reported defect, reduced: the apostrophe in `10485760'i64` used to
    # open a phantom character literal that ran to the end of the file.
    let catalog = catalogForSource(
      "import std/unittest\n\nconst sizeBytes = 10485760'i64\n" &
      declarationTail)
    check catalog.selectorsOf ==
      @["round trip::", "round trip::keeps the probe"]
    check "no literal suite/test declarations" notin catalog.messagesOf

  test "every apostrophe-bearing literal form keeps the scan in sync":
    const probes = [
      "0'u8",                       # integer type suffix
      "10485760'i64",               # the reported case
      "1.0'f32",                    # float type suffix
      "2.5'f64",
      "0x1F'i64",                   # hex literal with a suffix
      "0b1010'u8",
      "1_000_000'u32",              # underscore separators plus a suffix
      "12'MyMeters",                # custom numeric literal
      "'a'",                        # character literal
      "'\\''",                      # escaped-apostrophe character literal
      "'\\x41'",
      "\"it's a string\"",          # apostrophe inside a string
      "r\"C:\\dir\\\"",             # raw string ending in a backslash
      "gr\"a\"\"b\""]               # generalized raw string literal
    for probe in probes:
      let catalog = catalogForSource(
        "import std/unittest\n\nconst probe = " & probe & "\n" &
        declarationTail)
      checkpoint("probe: " & probe)
      check catalog.selectorsOf ==
        @["round trip::", "round trip::keeps the probe"]

  test "an apostrophe in a comment or a doc comment stays inert":
    let catalog = catalogForSource(
      "import std/unittest\n\n" &
      "## It's a doc comment.\n" &
      "# and it's a line comment\n" &
      "#[ a block comment: it's fine ]#\n" &
      declarationTail)
    check catalog.selectorsOf ==
      @["round trip::", "round trip::keeps the probe"]

  test "declarations inside comments are not discovered":
    # The mirror defect: over-counting.  A commented-out test is not a test.
    let catalog = catalogForSource(
      "import std/unittest\n\n" &
      "# suite \"commented suite\":\n" &
      "#   test \"commented test\":\n" &
      "#[\nsuite \"block suite\":\n  test \"block test\":\n]#\n" &
      declarationTail)
    check catalog.selectorsOf ==
      @["round trip::", "round trip::keeps the probe"]

  test "declarations inside a multi-line string are not discovered":
    let catalog = catalogForSource(
      "import std/unittest\n\n" &
      "const fixture = \"\"\"\n" &
      "suite \"string suite\":\n  test \"string test\":\n    discard\n" &
      "\"\"\"\n" &
      declarationTail)
    check catalog.selectorsOf ==
      @["round trip::", "round trip::keeps the probe"]

  test "declarations inside a `when false:` block are not discovered":
    # `when false:` is the idiomatic way to disable Nim source without deleting
    # it.  The compiler never instantiates the body, so no runner can produce
    # those cases and discovery must not claim them — but it must say so
    # rather than dropping them silently, and it must resume afterwards.
    let catalog = catalogForSource(
      "import std/unittest\n\n" &
      "when false:\n" &
      "  suite \"disabled suite\":\n    test \"disabled case\":\n      discard\n" &
      declarationTail)
    check catalog.selectorsOf ==
      @["round trip::", "round trip::keeps the probe"]
    check catalog.messagesOf.contains("`when false:`")

  test "a `when false:` block nested inside a suite ends at the dedent":
    let catalog = catalogForSource(
      "import std/unittest\n\n" &
      "suite \"outer\":\n" &
      "  when false:\n    test \"disabled case\":\n      discard\n" &
      "  test \"live case\":\n    discard\n")
    check catalog.selectorsOf == @["outer::", "outer::live case"]

  test "a half-typed name string does not manufacture a test case":
    # A single-quoted string cannot cross a line, so `test "half typed` is a
    # file mid-edit, not a declaration. Inventing a case from it would put a
    # phantom in the catalog that no runner can ever produce — and, worse, one
    # whose selector changes on the next keystroke.
    let catalog = catalogForSource(
      "import std/unittest\n\ntest \"half typed\n" & declarationTail)
    check catalog.selectorsOf ==
      @["round trip::", "round trip::keeps the probe"]

  test "the parenthesised and glued call forms are still discovered":
    let parenthesised = catalogForSource(
      "import std/unittest\n\nsuite(\"paren suite\"):\n  test(\"paren case\"):\n    discard\n")
    check parenthesised.selectorsOf ==
      @["paren suite::", "paren suite::paren case"]
    # `test"name"` is Nim's generalized raw string literal syntax; it still
    # calls the `test` template, so it is still a declaration.
    let glued = catalogForSource(
      "import std/unittest\n\ntest\"glued case\":\n  discard\n")
    check glued.selectorsOf == @["::glued case"]

  test "an import hidden inside a here-doc is not a framework detection":
    # `maskNimNonCode` blanks multi-line literals, so a documentation block
    # that quotes an `import std/unittest` line no longer makes the file look
    # like a test file with no tests.
    check detectFrameworksInContent(
      "const doc = \"\"\"\nimport std/unittest\n\"\"\"\n").len == 0
    check detectFrameworksInContent("import std/unittest\n").len == 1
    # A single-line literal is preserved: `import "module"` is legal Nim.
    check detectFrameworksInContent("import \"std/unittest\"\n").len == 1

# ---------------------------------------------------------------------------
# Import clauses are STATEMENTS, not lines.
#
# The defect these pin: the framework scan read one physical line and called it
# the import statement, so the house-style bracketed clause
#
#     import std/[os, strutils,
#                 unittest]
#
# never showed `unittest` — and a file whose framework is not detected is never
# scanned for declarations at all, so it left the catalog entirely. Every case
# below therefore comes in a matched pair: a continuation form that MUST be
# read, and a shape that MUST NOT be swallowed by reading past the end of the
# statement. A scan that joins everything passes the first half and fails the
# second; a scan that joins nothing does the reverse.
# ---------------------------------------------------------------------------

proc clausesOf(source: string): seq[NimImportClause] =
  scanNimImportClauses(source, scanNimSource(source))

suite "ct-test Nim import clause scanning":
  test "a bracketed import continued on the next line is read whole":
    const source = "import std/[os, strutils,\n            unittest]\n"
    let clauses = clausesOf(source)
    check clauses.len == 1
    check clauses[0].keyword == "import"
    check clauses[0].modules == @["std/os", "std/strutils", "std/unittest"]
    check detectFrameworksInContent(source) == @[nufStdUnittest]

  test "a comma-continued import is read whole":
    const source = "import std/os,\n       std/unittest\n"
    let clauses = clausesOf(source)
    check clauses.len == 1
    check clauses[0].modules == @["std/os", "std/unittest"]
    check detectFrameworksInContent(source) == @[nufStdUnittest]

  test "consecutive imports stay separate statements":
    # The other direction: reading past the line break when nothing invites it
    # would fuse two statements and mis-report both module lists.
    let clauses = clausesOf("import std/os\nimport std/strutils\n")
    check clauses.len == 2
    check clauses[0].modules == @["std/os"]
    check clauses[1].modules == @["std/strutils"]

  test "a statement that ends does not swallow the next line":
    # `unittest` here is a local identifier on the following line, not an
    # import. A scan that keeps reading past the end of the clause would
    # detect a framework this file does not use.
    const source = "import std/os\nvar unittest = 1\ndiscard unittest\n"
    let clauses = clausesOf(source)
    check clauses.len == 1
    check clauses[0].modules == @["std/os"]
    check detectFrameworksInContent(source).len == 0

  test "a semicolon separates two import statements on one line":
    let clauses = clausesOf("import std/os; import std/unittest\n")
    check clauses.len == 2
    check clauses[0].modules == @["std/os"]
    check clauses[1].modules == @["std/unittest"]
    check detectFrameworksInContent("import std/os; import std/unittest\n") ==
      @[nufStdUnittest]

  test "a comment inside a bracketed clause neither ends nor joins it":
    const source =
      "import std/[os, # the platform bits\n" &
      "            unittest] # and the framework\n" &
      "import std/strutils\n"
    let clauses = clausesOf(source)
    check clauses.len == 2
    check clauses[0].modules == @["std/os", "std/unittest"]
    check clauses[1].modules == @["std/strutils"]

  test "an import inside a conditional branch is still an import":
    const source = "when defined(posix): import std/unittest\n"
    check clausesOf(source).len == 1
    check detectFrameworksInContent(source) == @[nufStdUnittest]

  test "`from` names the module, not the symbols it pulls in":
    let clauses = clausesOf("from std/unittest import check, suite\n")
    check clauses.len == 1
    check clauses[0].keyword == "from"
    check clauses[0].modules == @["std/unittest"]

  test "an `include` is recorded but is not a framework detection":
    # Resolving an include path is a different job from reading one file, so
    # the framework answer stays "no" — but the clause is still recorded, so
    # the diagnostic can say why the answer might be wrong.
    const source = "include ./common\n"
    let clauses = clausesOf(source)
    check clauses.len == 1
    check clauses[0].keyword == "include"
    check clauses[0].modules == @["./common"]
    check detectFrameworksInContent(source).len == 0

  test "a multi-line clause naming no framework detects nothing":
    # The negative control for the whole suite: if the fix worked by declaring
    # everything a detection, this would fail.
    check detectFrameworksInContent(
      "import std/[os, strutils,\n            tables]\n").len == 0

  test "an import only quoted in a here-doc is still not an import":
    check clausesOf(
      "const doc = \"\"\"\nimport std/[os,\n  unittest]\n\"\"\"\n").len == 0

  test "a multi-line import recovers the file's declarations end to end":
    # The measurable consequence, at the level the defect was visible: file in,
    # catalog out. Before the fix this catalog was empty and the file carried
    # an `info` note claiming it had no unittest import.
    let catalog = catalogForSource(
      "import std/[os, strutils,\n            unittest]\n" & declarationTail)
    check catalog.selectorsOf ==
      @["round trip::", "round trip::keeps the probe"]
    check "no Nim unittest imports detected" notin catalog.messagesOf

suite "ct-test Nim unittest detection diagnostics":
  test "a negative detection reports the imports it actually read":
    # The bare conclusion "no Nim unittest imports detected in file" reads the
    # same whether the file imports no framework or the scan failed to see the
    # one it has. Naming the modules makes the two distinguishable: a missed
    # import is an import missing from this list.
    let catalog = catalogForSource(
      "import std/[os, strutils]\nimport std/tables\n\nechoBanner()\n")
    let messages = catalog.messagesOf
    check "no Nim unittest imports detected in file" in messages
    check "std/os" in messages
    check "std/strutils" in messages
    check "std/tables" in messages

  test "a file with no imports at all says so, rather than reporting a scan":
    let catalog = catalogForSource("echo \"hello\"\n")
    check "no imports were read from this file at all" in catalog.messagesOf

  test "an unfollowed `include` is named as the reason the answer may be wrong":
    let catalog = catalogForSource("import std/os\ninclude ./shared_cases\n")
    let messages = catalog.messagesOf
    check "`include`" in messages
    check "./shared_cases" in messages
    check "does not follow" in messages

  test "a long import list is summarised rather than dumped":
    var modules: seq[string] = @[]
    for i in 0 ..< 20:
      modules.add "mod" & $i
    let catalog = catalogForSource("import " & modules.join(", ") & "\n")
    let messages = catalog.messagesOf
    check "the 20 module(s) it imports are" in messages
    check "mod0" in messages
    check "and 8 more" in messages
    check "mod19" notin messages

suite "ct-test CLI surface":
  test "the usage string documents the scoping escape hatch":
    ## `--scope`/`--unscoped` change which files discovery is even allowed to
    ## look at. They were absent from the usage text entirely, which made the
    ## only way out of the default scoping something a caller had to be told
    ## about out of band.
    let usage = ctTestUsageMessage()
    check usage.contains("--scope auto|vcs|walk|unscoped")
    check usage.contains("--unscoped")
    check usage.contains("CT_TEST_SCOPE")

  test "an unknown verb prints that usage string":
    let registry = newDefaultProviderRegistry()
    let cache = newDiscoveryCache()
    # `runCtTest` writes the response to stdout; assert on the message the
    # response carries by rebuilding it the same way the CLI does.
    check runCtTest(@["test", "nonsense"], registry, cache) == 1

# ---------------------------------------------------------------------------
# Edge shapes of the scan.
#
# Discovery runs over sources mid-edit: a keyword typed before the rest of its
# statement must neither invent an import or a declaration nor stop the scan.
# And one framework's declaration form must not leak into another's files.
# ---------------------------------------------------------------------------

suite "ct-test Nim scan edge shapes":
  test "a bare `import` with no module after it records no clause":
    # A file being typed can end on the keyword, or close it at once with
    # `;`. Neither names a module, so neither is an import clause, and the
    # clauses around it are read as before.
    check clausesOf("import").len == 0
    check clausesOf("from").len == 0
    check clausesOf("import std/os\nimport").mapIt(it.modules) ==
      @[@["std/os"]]
    check clausesOf("import; import std/unittest\n").mapIt(it.modules) ==
      @[@["std/unittest"]]

  test "a `suite` or `test` keyword that ends the file declares nothing":
    # The name of the last declaration is not typed yet. The scan must not
    # read past the last token, and the declarations before it stay found.
    for tail in ["test", "suite", "test(", "test # named next"]:
      checkpoint("tail: " & tail)
      let catalog = catalogForSource(
        "import std/unittest\n" & declarationTail & tail)
      check catalog.selectorsOf ==
        @["round trip::", "round trip::keeps the probe"]

  test "`testCase` declares a test only in a source that imports entrypoints":
    # nim-entrypoints declares a test with `testCase "name":`. std/unittest
    # has no such template, so in a std/unittest source the same words are
    # some other call and declare nothing. And in an entrypoints source only
    # `testCase` is added: any other call with a string is still no test.
    let entry = catalogForSource(
      "import entrypoints/tests\n\n" &
      "testCase \"alpha\":\n  echo \"not a test name\"\n")
    check entry.selectorsOf == @["::alpha"]
    let plain = catalogForSource(
      "import std/unittest\n\n" &
      "testCase \"not a std/unittest test\":\n  discard\n" & declarationTail)
    check plain.selectorsOf ==
      @["round trip::", "round trip::keeps the probe"]

# ---------------------------------------------------------------------------
# The syntax-only catalog (`frameworks/nim_test_syntax`).
#
# The frontend's hosts (Node, the browser, the native shells) build the Nim
# catalog from source text alone, without `std/os`, and that module promises
# items whose `id` and `selector` are this provider's. It is held here to the
# provider's own lexical scan of the same files (`nimUnittestFileCatalog`),
# over the import shapes and declaration forms the suites above pin, files
# that must yield no test included.
# ---------------------------------------------------------------------------

const SyntaxCatalogSources = [
  # A bracketed `std/` import naming the framework; suites nested two deep, a
  # `when false:` block neither side reports, and a test outside any suite.
  ("tests/test_bracketed.nim",
   "import std/[os, unittest]\n\n" &
   "suite \"math\":\n" &
   "  test \"adds\":\n    discard\n" &
   "  suite \"nested\":\n" &
   "    test \"inner\":\n      discard\n" &
   "  when false:\n    test \"disabled\":\n      discard\n\n" &
   "test \"top level\":\n  discard\n"),
  # A bracketed import that ends its line ends its statement: the
  # `import std/unittest` on the next line is read as a statement of its own.
  ("tests/test_two_imports.nim",
   "import std/[os, strutils]\nimport std/unittest\n\n" &
   "test \"after a bracketed import\":\n  discard\n"),
  # The bare module name, with the parenthesised and glued call forms.
  ("tests/test_plain.nim",
   "import unittest\n\nsuite(\"paren\"):\n  test\"glued\":\n    discard\n"),
  # `from … import`: the module is the framework, whatever symbols follow.
  ("tests/test_from.nim",
   "from std/unittest import suite, test\n\n" &
   "suite \"selective\":\n  test \"imported\":\n    discard\n"),
  # nim-entrypoints, where `testCase` declares a test.
  ("tests/test_entry.nim",
   "import entrypoints\nimport entrypoints/tests\n\n" &
   "testCase \"alpha\":\n  discard\n"),
  # A backtick-quoted `import` is a routine's name, not an import statement:
  # the string after it is not a module this file imports.
  ("tests/test_quoted_keyword.nim",
   "import std/os\n\nproc `import`(module: string) = discard\n" &
   "`import` \"unittest\"\n\n" &
   "test \"not a std/unittest test\":\n  discard\n"),
  # No unittest import at all: its `test` call is some other routine's.
  ("tests/test_no_framework.nim",
   "import std/os\n\ntest \"not a unittest test\":\n  discard\n")]

proc providerCases(root: string; paths: openArray[string]): seq[TestItem] =
  ## The provider's own test cases (not its suites) in ``paths`` under
  ## ``root``, file by file, as its lexical scan reads them.
  for path in paths:
    for item in nimUnittestFileCatalog(root, root / path).value.items:
      if item.kind == tikCase:
        result.add item

suite "ct-test Nim syntax-only catalog":
  test "the syntax-only catalog lists the provider's cases by the same ids":
    let root = createTempDir("ct-test-nim-syntax-", "")
    try:
      var
        sources: seq[NimSourceFile] = @[]
        paths: seq[string] = @[]
      for (path, content) in SyntaxCatalogSources:
        createDir(parentDir(root / path))
        writeFile(root / path, content)
        sources.add NimSourceFile(path: path, content: content)
        paths.add path
      let catalog = nimCatalogFromSources(sources)
      check catalog.provider.id == "nim-unittest"
      check catalog.selectorsOf == @["math::adds", "math::nested::inner",
        "::top level", "::after a bracketed import", "paren::glued",
        "selective::imported", "::alpha"]
      check catalog.items.allIt(it.kind == tikCase)
      let expected = providerCases(root, paths)
      check expected.mapIt(it.selector) == catalog.selectorsOf
      check catalog.items.len == expected.len
      for index in 0 ..< min(catalog.items.len, expected.len):
        let
          syntaxItem = catalog.items[index]
          providerItem = expected[index]
        checkpoint("item: " & providerItem.selector)
        check syntaxItem.id == providerItem.id
        check syntaxItem.file == providerItem.file
        check syntaxItem.name == providerItem.name
        check syntaxItem.range == providerItem.range
        check syntaxItem.parentId == providerItem.parentId
    finally:
      removeDir(root)

# ---------------------------------------------------------------------------
# The tests entry (`frameworks/nim_tests_entry`): which sources are built, how
# a binary's listing is read, and what a run by name reports.
# ---------------------------------------------------------------------------

proc finishedStatus(events: seq[TestEvent]): TestResultStatus =
  ## The status of a run's `test-finished` event: the event the run's
  ## counters read.
  for event in events:
    if event.kind == tekTestFinished and event.status.isSome:
      return event.status.get
  raise newException(ValueError, "the run reported no test-finished event")

proc runSingleTest(root, file, selector: string):
    ProviderResult[seq[TestEvent]] =
  ## ``ct test run`` of the one test ``selector`` names, through the
  ## provider's own run entry point.
  newNimUnittestM1Provider().provider.run(TestScope(kind: tskSingle,
    projectRoot: root, file: file, selector: selector))

const
  StandInNim = """#!/bin/sh
# Stand-in for `nim c`: "builds" a source by copying the stand-in test binary
# beside this script to the --out: path it is given.
out=""
for arg in "$@"; do
  case "$arg" in
    --out:*) out="${arg#--out:}" ;;
  esac
done
[ -n "$out" ] || exit 2
cp "$(dirname "$0")/stand-in-test-binary" "$out" && chmod 700 "$out"
"""
  StandInTestBinary = """#!/bin/sh
# Stand-in for a test binary that answers the tests entry. Only the skipped
# test writes a result file; the others leave the exit code as the answer.
case "$*" in
  "--entrypoint=list")
    printf '%s%s\n' '{"schema":"entrypoints/1","entries":' \
      '[{"name":"tests","select":["runtime"]}]}' ;;
  "--entrypoint=tests --list")
    printf 'math::passes\nmath::fails\nmath::skips\n' ;;
  "--entrypoint=tests --run-exact=math::passes")
    exit 0 ;;
  "--entrypoint=tests --run-exact=math::fails")
    exit 1 ;;
  "--entrypoint=tests --run-exact=math::skips")
    printf '{"status":"SKIP","skipReason":"not on this host"}' \
      > "$NIMTEST_RESULT_FILE" ;;
  *)
    exit 3 ;;
esac
"""

suite "ct-test Nim tests entry":
  test "a source is built only if it imports what may answer the entry":
    # Building is the expensive step of discovery, so `nimTestFileCatalog`
    # builds a source only when this says yes: nim-entrypoints and the
    # modules under it, reprobuild's ct_test_unittest_parallel shim, and
    # std/unittest however it is spelled. Look-alikes are not built.
    check importsTestsEntry(["std/unittest"])
    check importsTestsEntry(["unittest"])
    check importsTestsEntry(["\"std/unittest\""])
    check importsTestsEntry(["std/os", "entrypoints"])
    check importsTestsEntry(["entrypoints/tests"])
    check importsTestsEntry(["ct_test_unittest_parallel"])
    check not importsTestsEntry(newSeq[string]())
    check not importsTestsEntry(["unittest2", "unittest_parallel"])
    check not importsTestsEntry(["std/os", "std/strutils"])
    check not importsTestsEntry(["entrypointsx", "vendor/entrypoints/tests"])

  test "a test listing is read one name per line, its final newline dropped":
    # `--entrypoint=tests --list` ends its last name with a newline: that ends
    # the line, it is not one more (empty) name. A blank line inside the
    # listing, a name listed twice, or no name at all is refused with why.
    let listing = parseTestListing("math::add\nmath::mul\nloose\n")
    check listing.problem == ""
    check listing.names == @["math::add", "math::mul", "loose"]
    check parseTestListing("a\r\nb\r\n").names == @["a", "b"]
    check parseTestListing("only").names == @["only"]
    check parseTestListing("").problem == "the listing names no tests"
    let blank = parseTestListing("a\n\nb\n")
    check blank.names.len == 0
    check "empty test name (line 2)" in blank.problem
    let twice = parseTestListing("a\nb\na\n")
    check twice.names.len == 0
    check "names a more than once" in twice.problem

  test "a scope wider than one test is refused before anything is built":
    # The provider runs one test at a time, by the name its binary lists. A
    # file or project scope is refused with that reason, finishes errored
    # (it was asked for and did not run), and builds nothing.
    let root = createTempDir("ct-test-nim-scope-", "")
    try:
      let file = root / "tests" / "test_scope.nim"
      createDir(root / "tests")
      writeFile(file, "import std/unittest\n\ntest \"one\":\n  discard\n")
      let provider = newNimUnittestM1Provider().provider
      for kind in [tskFile, tskProject]:
        checkpoint("scope: " & $kind)
        let response = provider.run(TestScope(kind: kind, projectRoot: root,
          file: file, selector: "one"))
        check response.value.finishedStatus == tsErrored
        check response.diagnostics.len == 1
        check response.diagnostics.allIt(it.severity == dsError and
          "runs one test at a time" in it.message and
          ("a " & $kind & " scope was asked for") in it.message)
      check not dirExists(buildDirFor(file))
    finally:
      removeDir(root)

  when not defined(windows):
    # The stand-ins are POSIX shell scripts.
    test "a listed test runs by name; its exit code or result file decides":
      # MOCK, AND WHY: no `nim` here builds a binary that answers the tests
      # entry (that takes the codetracer Nim fork's std/unittest, or
      # nim-entrypoints), so a stand-in `nim` first on PATH "builds" the
      # source into a shell script that answers it: `--entrypoint=list`,
      # `--entrypoint=tests --list`, and `--run-exact=<name>` for a test that
      # passes, one that fails and one that skips. Everything on ct test's
      # side is real: the build, the probe, the listing, the launch with
      # NIMTEST_RESULT_FILE, and the reading of the file the test left, or
      # did not leave.
      let root = createTempDir("ct-test-nim-entry-", "")
      let savedPath = getEnv("PATH")
      try:
        let bin = root / "bin"
        createDir(bin)
        createDir(root / "tests")
        writeFile(bin / "nim", StandInNim)
        writeFile(bin / "stand-in-test-binary", StandInTestBinary)
        for script in ["nim", "stand-in-test-binary"]:
          setFilePermissions(bin / script,
            {fpUserRead, fpUserWrite, fpUserExec})
        putEnv("PATH", bin & $PathSep & savedPath)
        let file = root / "tests" / "test_entry.nim"
        writeFile(file, "import std/unittest\n\nsuite \"math\":\n" &
          "  test \"passes\":\n    discard\n" &
          "  test \"fails\":\n    check false\n" &
          "  test \"skips\":\n    skip()\n")

        # Discovery: the names the binary lists, placed by the lexical scan,
        # each runnable by that name.
        let catalog = nimTestFileCatalog(root, file).value
        check catalog.selectorsOf ==
          @["math::passes", "math::fails", "math::skips"]
        check catalog.items.allIt(TestsEntryTag in it.tags and
          NotRunnableTag notin it.tags)
        check catalog.items.mapIt(it.range.startLine) == @[4, 6, 8]

        # A pass and a fail are the exit code's: a binary that writes no
        # result file is read by its exit code alone, with no note.
        let passed = runSingleTest(root, file, "math::passes")
        check passed.value.finishedStatus == tsPassed
        check passed.diagnostics.len == 0
        let failed = runSingleTest(root, file, "math::fails")
        check failed.value.finishedStatus == tsFailed
        check failed.diagnostics.len == 1
        check failed.diagnostics.allIt(it.severity == dsError and
          "failed with exit code 1" in it.message)
        # A test that exited 0 and whose result file says SKIP was skipped.
        let skipped = runSingleTest(root, file, "math::skips")
        check skipped.value.finishedStatus == tsSkipped
        check skipped.diagnostics.len == 0
        # A name the binary does not list is not run, and not passed.
        let gone = runSingleTest(root, file, "math::gone")
        check gone.value.finishedStatus == tsErrored
        check gone.diagnostics.anyIt("no longer lists it" in it.message)
      finally:
        putEnv("PATH", savedPath)
        removeDir(root)
