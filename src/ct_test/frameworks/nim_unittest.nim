## OUTSTANDING VERIFICATION OBLIGATION (recorded 2026-08-14, PR #622)
##
## The lexical-scanner rewrite in this provider was merged on the evidence of
## `ct-test-release-gate` alone, which passed (16m49s, run 31706159237). The
## other gate that exercises this code, `ct-test-providers` (the "ct-test
## cross-language provider gate"), was NOT green: it failed in 2m48s in the same
## run, in `Setup dev env`, as part of the workspace-lock outage that PR #623
## fixed. It therefore never reached this provider and says nothing about it
## either way.
##
## So: this provider has no green `ct-test-providers` run behind it.
## `ct-test-providers` MUST be observed green before the next change that
## touches this file or `../nim_lexer`. Do not treat a passing
## `ct-test-release-gate` as covering it -- the two gates have deliberately
## different prerequisites (see the block comment above `ct-test-release-gate`
## in `.github/workflows/codetracer.yml`), and only the providers gate drives
## the real recorder siblings.
##
## Delete this note once such a run exists, and cite it.

import std/[algorithm, options, os, sequtils, strutils, tables]

import ../contracts
import ../discovery
import ../nim_lexer
import nim_tests_entry
import nim_test_syntax

export nim_test_syntax

# The declaration scan, the import detection and the provider's identity moved
# to `nim_test_syntax.nim`, which imports no `os`, so the Test Results pane
# reads Nim tests with the same code (see that module).

proc normalizedRelative(projectRoot, filePath: string): string =
  relativePath(filePath, projectRoot).replace("\\", "/")


proc itemFromDeclaration(
    info: TestProviderInfo;
    projectRoot, filePath: string;
    declaration: NimUnitDeclaration;
    idsBySelector: Table[string, string]): TestItem =
  itemFromDeclaration(info, normalizedRelative(projectRoot, filePath),
                      declaration, idsBySelector)

type
  LexedFile = object
    ## One source as the lexical scan read it.
    catalog: TestCatalog
    declarations: seq[NimUnitDeclaration]
    clauses: seq[NimImportClause]

proc lexNimFile(projectRoot, filePath: string): LexedFile =
  let info = providerInfo()
  result.catalog = TestCatalog(schemaVersion: TestCatalogSchemaVersion,
    provider: info, items: @[], diagnostics: @[])
  let content = readFile(filePath)
  # Tokenize ONCE and hand the same stream to both consumers: this runs over
  # every candidate file in a workspace, and a second scan per file is a
  # second pass over every byte of the project's source for no new information.
  let tokens = scanNimSource(content)
  # Read the import clauses once: the framework answer and the diagnostic that
  # explains a negative answer are two readings of the same evidence.
  result.clauses = scanNimImportClauses(content, tokens)
  let frameworks = detectFrameworksInClauses(result.clauses)
  var catalogDiagnostics = unsupportedDiagnostics(filePath, frameworks)
  var items: seq[TestItem] = @[]

  # The shim re-exports std/unittest's `suite`/`test`, and nim-entrypoints
  # declares tests with `testCase` (and runs std/unittest ones in `tests:`
  # blocks), so all three are read the same way.
  if frameworks.anyIt(it in {nufStdUnittest, nufCtTestShim, nufEntrypoints}):
    let parsed = parseNimUnittestDeclarations(content, tokens, filePath,
      testCases = nufEntrypoints in frameworks)
    catalogDiagnostics.add parsed.diagnostics
    result.declarations = parsed.value
    var idsBySelector = initTable[string, string]()
    for declaration in parsed.value:
      let item = itemFromDeclaration(info, projectRoot, filePath, declaration, idsBySelector)
      idsBySelector[declaration.selector] = item.id
      items.add item
    if items.len == 0:
      catalogDiagnostics.add diagnostic(
        dsWarning,
        "std/unittest import detected but no literal suite/test declarations were found",
        filePath)
  elif frameworks.len == 0:
    catalogDiagnostics.add diagnostic(
      dsInfo,
      noFrameworkMessage(result.clauses),
      filePath)
  result.catalog.items = items
  result.catalog.diagnostics = catalogDiagnostics

proc notNimSource(filePath: string): ProviderResult[TestCatalog] =
  ProviderResult[TestCatalog](
    diagnostics: @[diagnostic(dsWarning, "not a Nim source file", filePath)],
    value: TestCatalog(schemaVersion: TestCatalogSchemaVersion,
      provider: providerInfo(), items: @[], diagnostics: @[]))

proc nimUnittestFileCatalog*(projectRoot, filePath: string): ProviderResult[TestCatalog] =
  ## The tests of one file as the lexical scan reads them, building nothing.
  ## Every item carries ``NotRunnableTag``. ``nimTestFileCatalog`` is what
  ## discovery uses: it replaces these with the binary's own list when the
  ## file can be built and asked.
  if not filePath.endsWith(".nim"):
    return notNimSource(filePath)
  ProviderResult[TestCatalog](diagnostics: @[],
    value: lexNimFile(projectRoot, filePath).catalog)

proc locate(declarations: seq[NimUnitDeclaration]; name: string):
    Option[NimUnitDeclaration] =
  ## The declaration the scan read for the test the binary lists as
  ## ``name``. The scan spells a test outside any suite ``::<test>``; the
  ## tests entry spells it ``<test>``. Inside a suite both are
  ## ``<suite>::<test>``.
  for declaration in declarations:
    if declaration.kind == nudTest and
        (declaration.selector == name or declaration.selector == "::" & name):
      return some(declaration)
  none(NimUnitDeclaration)

proc listedCatalog(projectRoot, filePath: string; lexed: LexedFile;
    collected: EntryCollection): TestCatalog =
  ## One item per name the binary listed, in listing order: these are the
  ## tests ``ct test`` can run, by exactly that name. The scan's declarations
  ## only place them in the source. Suites are not items: the binary lists
  ## tests, and a suite item would be a unit the run cannot run by a name.
  let info = providerInfo()
  let relative = normalizedRelative(projectRoot, filePath)
  result = TestCatalog(schemaVersion: TestCatalogSchemaVersion,
    provider: info, items: @[], diagnostics: @[])
  var unplaced: seq[string] = @[]
  for name in collected.names:
    let declaration = lexed.declarations.locate(name)
    var item = TestItem(
      id: makeTestItemId(info.id, info.language, info.framework, relative,
        name),
      providerId: info.id,
      language: info.language,
      framework: info.framework,
      name: name,
      kind: tikCase,
      file: relative,
      range: SourceRange(startLine: 1, startColumn: 1, endLine: 1,
        endColumn: 1),
      selector: name,
      parentId: "",
      tags: @["nim", TestsEntryTag],
      location: LocationProvenance(
        source: lskFramework,
        detail: "listed by the built test binary's " & TestsEntryArg & " " &
          TestsEntryListArg & "; not placed in the source by the lexical " &
          "scanner",
        confidence: lcUnknown),
      stale: false,
      staleReason: "")
    if declaration.isSome:
      let found = declaration.get
      item.name = found.name
      item.range = SourceRange(startLine: found.line,
        startColumn: found.column, endLine: found.line,
        endColumn: found.endColumn)
      item.location.detail = "listed by the built test binary's " &
        TestsEntryArg & " " & TestsEntryListArg & "; placed in the source " &
        "by the lexical scanner"
      item.location.confidence = lcHigh
    else:
      unplaced.add name
    result.items.add item
  result.diagnostics.add diagnostic(dsInfo,
    $collected.names.len & " test(s) listed by the built binary's " &
    TestsEntryArg & " " & TestsEntryListArg & " (" & collected.binary & ")",
    filePath)
  if unplaced.len > 0:
    result.diagnostics.add diagnostic(dsInfo,
      $unplaced.len & " listed test(s) have no literal declaration the " &
      "lexical scanner can place, so they point at the top of the file: " &
      unplaced.join(", "), filePath)

proc nimTestFileCatalog*(projectRoot, filePath: string): ProviderResult[TestCatalog] =
  ## The tests of one file, for discovery. A file that imports something
  ## answering the tests entry is built and its binary asked
  ## (``nim_tests_entry``): its items are then what the binary lists, and
  ## the run runs each by name. Otherwise, or when the file does not build
  ## or its binary has no tests entry, the lexical scan's items are the
  ## answer, marked ``NotRunnableTag``, and a diagnostic says why the binary
  ## was not used.
  if not filePath.endsWith(".nim"):
    return notNimSource(filePath)
  let lexed = lexNimFile(projectRoot, filePath)
  var modules: seq[string] = @[]
  for clause in lexed.clauses:
    if clause.keyword != "include":
      modules.add clause.modules
  if not importsTestsEntry(modules):
    return ProviderResult[TestCatalog](diagnostics: @[], value: lexed.catalog)
  let collected = collectThroughEntry(projectRoot, filePath)
  if collected.kind == eckListed:
    return ProviderResult[TestCatalog](diagnostics: @[],
      value: listedCatalog(projectRoot, filePath, lexed, collected))
  var fallback = lexed.catalog
  fallback.diagnostics.add diagnostic(dsWarning,
    "this file's tests were found by reading the source and cannot be run " &
    "by ct test: " & collected.problem, filePath)
  ProviderResult[TestCatalog](diagnostics: @[], value: fallback)

proc isCandidateNimTestFile(path: string): bool =
  if not path.endsWith(".nim") or not fileExists(path):
    return false
  let normalized = path.replace("\\", "/")
  let filename = splitFile(path).name.toLowerAscii
  normalized.contains("/tests/") or filename.startsWith("test") or filename.endsWith("_test")

proc nimProjectFiles(projectRoot: string): seq[string] =
  for path in walkWorkspaceFiles(projectRoot):
    if isCandidateNimTestFile(path):
      result.add path
  result.sort(system.cmp[string])

proc detectProject(projectRoot: string): ProviderResult[bool] =
  if not dirExists(projectRoot):
    return ProviderResult[bool](diagnostics: @[], value: false)
  for marker in [".nimble", "nim.cfg", "config.nims"]:
    if fileExists(projectRoot / marker):
      return ProviderResult[bool](diagnostics: @[], value: true)
  for kind, path in walkDir(projectRoot):
    if kind == pcFile and path.endsWith(".nimble"):
      return ProviderResult[bool](diagnostics: @[], value: true)
  # Last resort for a Nim workspace with no project marker at all: look for a
  # unittest import in the sources themselves. This reads file contents, so it
  # is the single most expensive probe in the registry — restricting it to the
  # workspace's own files (rather than every ``.nim`` reachable from the root,
  # vendored compiler checkouts included) is what keeps it affordable.
  #
  # A source file that cannot be read is not evidence either way; skipping it
  # beats letting an ``IOError`` abort the whole discovery.
  for path in walkWorkspaceFiles(projectRoot):
    if path.endsWith(".nim"):
      var content = ""
      try:
        content = readFile(path)
      except IOError, OSError:
        continue
      let frameworks = detectFrameworksInContent(content)
      if frameworks.len > 0:
        return ProviderResult[bool](diagnostics: @[], value: true)
  ProviderResult[bool](diagnostics: @[], value: false)

proc discoverFileImpl(projectRoot, filePath: string): ProviderResult[TestCatalog] =
  nimTestFileCatalog(projectRoot, filePath)

proc discoverProjectImpl(projectRoot: string): ProviderResult[TestCatalog] =
  let info = providerInfo()
  var catalog = TestCatalog(
    schemaVersion: TestCatalogSchemaVersion,
    provider: info,
    items: @[],
    diagnostics: @[])
  for path in nimProjectFiles(projectRoot):
    let fileResult = nimTestFileCatalog(projectRoot, path)
    catalog.items.add fileResult.value.items
    catalog.diagnostics.add fileResult.value.diagnostics
  ProviderResult[TestCatalog](diagnostics: @[], value: catalog)

proc locateTestsImpl(projectRoot, filePath: string): ProviderResult[seq[TestItem]] =
  let catalogResult = nimUnittestFileCatalog(projectRoot, filePath)
  ProviderResult[seq[TestItem]](
    diagnostics: catalogResult.value.diagnostics,
    value: catalogResult.value.items)

proc notImplementedEvents(scope: TestScope): ProviderResult[seq[TestEvent]] {.gcsafe.} =
  ProviderResult[seq[TestEvent]](
    diagnostics: @[diagnostic(dsWarning, "Nim unittest recording is not implemented", scope.file)],
    value: @[])

proc runNimTest(scope: TestScope): ProviderResult[seq[TestEvent]] {.gcsafe.} =
  ## Run one test its built binary lists, by that name
  ## (``nim_tests_entry.runThroughEntry``). Only listed items reach here:
  ## the others carry ``NotRunnableTag`` and the run refuses them first.
  runThroughEntry(NimUnittestProviderId, scope)

proc parseEventUnsupported(raw: string): ProviderResult[TestEvent] {.gcsafe.} =
  ProviderResult[TestEvent](
    diagnostics: @[diagnostic(dsWarning, "Nim unittest event parsing is not implemented in M2")],
    value: TestEvent(schemaVersion: TestEventSchemaVersion, providerId: NimUnittestProviderId))

proc mapTraceUnsupported(
    catalog: TestCatalog;
    traces: seq[TraceMetadata]): ProviderResult[Table[string, TraceMetadata]] {.gcsafe.} =
  ProviderResult[Table[string, TraceMetadata]](
    diagnostics: @[diagnostic(dsWarning, "Nim unittest trace entry-point mapping is not implemented in M2")],
    value: initTable[string, TraceMetadata]())

proc newNimUnittestM1Provider*(): M1Provider =
  var provider = TestProvider(info: providerInfo())
  provider.detect = proc(projectRoot: string): ProviderResult[bool] {.gcsafe.} =
    detectProject(projectRoot)
  provider.discoverFile = proc(projectRoot, file: string): ProviderResult[TestCatalog] {.gcsafe.} =
    discoverFileImpl(projectRoot, file)
  provider.discoverProject = proc(projectRoot: string): ProviderResult[TestCatalog] {.gcsafe.} =
    discoverProjectImpl(projectRoot)
  provider.locateTests = proc(projectRoot, file: string): ProviderResult[seq[TestItem]] {.gcsafe.} =
    locateTestsImpl(projectRoot, file)
  provider.run = runNimTest
  provider.record = notImplementedEvents
  provider.parseEvent = parseEventUnsupported
  provider.mapTraceEntryPoints = mapTraceUnsupported
  M1Provider(
    provider: provider,
    relevantConfigFiles: @["nim.cfg", "config.nims"])

proc newNimUnittestProviderRegistry*(): ProviderRegistry =
  ProviderRegistry(providers: @[newNimUnittestM1Provider()])
