import std/[json, options, os, osproc, sequtils, strutils, unittest]

import contracts
import ct_test
import discovery
import frameworks/js_playwright

const
  HomeSelector = "tests/home.spec.ts::home page > renders greeting"
  FailingSelector = "tests/form.spec.ts::form flow > fails on missing output"

proc playwrightRoot(): string =
  getCurrentDir() / "src/ct_test/fixtures/js_playwright_project"

proc homeSpec(): string =
  playwrightRoot() / "tests/home.spec.ts"

proc formSpec(): string =
  playwrightRoot() / "tests/form.spec.ts"

proc discoveryJson(): string =
  readFile(playwrightRoot() / PlaywrightJsonDiscoveryFile)

proc resultsJson(): string =
  readFile(playwrightRoot() / PlaywrightJsonResultsFile)

proc itemBySelector(catalog: TestCatalog; selector: string): TestItem =
  for item in catalog.items:
    if item.selector == selector:
      return item
  raise newException(ValueError, "missing selector: " & selector)

proc eventsOfKind(events: seq[TestEvent]; kind: TestEventKind): seq[TestEvent] =
  for event in events:
    if event.kind == kind:
      result.add event

proc finishedBySelector(events: seq[TestEvent]; selector: string): TestEvent =
  let id = makeTestItemId(
    JsPlaywrightProviderId,
    "javascript-typescript",
    JsPlaywrightFramework,
    selector.split("::")[0],
    selector)
  for event in events:
    if event.kind == tekTestFinished and event.testId == id:
      return event
  raise newException(ValueError, "missing finished event: " & selector)

proc catalogProviderIds(response: DiscoverResponse): seq[string] =
  response.catalogs.mapIt(it.provider.id)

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

suite "ct-test M8 Playwright provider":
  test "detects Playwright config and package markers":
    check hasPlaywrightProject(playwrightRoot())
    check newJsPlaywrightM1Provider().provider.detect(playwrightRoot()).value

  test "discovers Playwright tests from JSON reporter output":
    let parsed = parsePlaywrightCatalogJson(playwrightRoot(), discoveryJson())
    check parsed.diagnostics.len == 0
    let catalog = parsed.value
    check catalog.provider.id == JsPlaywrightProviderId
    check catalog.provider.capabilities.canRunFile
    check not catalog.provider.capabilities.canRunSingle
    check not catalog.provider.capabilities.canRecordFile
    check catalog.provider.capabilities.canCapturePerTestOutput
    check catalog.validateCatalog.valid
    check catalog.items.len == 5

    let home = catalog.itemBySelector(HomeSelector)
    let failing = catalog.itemBySelector(FailingSelector)
    check home.file == "tests/home.spec.ts"
    check home.range.startLine == 4
    check "project:chromium" in home.tags
    check failing.file == "tests/form.spec.ts"
    check failing.range.startLine == 9

  test "default discovery batches catalog items by requested file":
    let homeResponse = discover(
      DiscoverRequest(scope: dskFile, workspaceRoot: playwrightRoot(),
          file: homeSpec(), jsonOutput: true),
      newDefaultProviderRegistry(),
      newDiscoveryCache())
    check discoverExitCode(homeResponse) == 0
    check homeResponse.catalogProviderIds == @[JsPlaywrightProviderId]
    check homeResponse.catalogs[0].items.len == 2
    check homeResponse.catalogs[0].items[0].file == "tests/home.spec.ts"

    let formResponse = discover(
      DiscoverRequest(scope: dskFile, workspaceRoot: playwrightRoot(),
          file: formSpec(), jsonOutput: true),
      newDefaultProviderRegistry(),
      newDiscoveryCache())
    check discoverExitCode(formResponse) == 0
    check formResponse.catalogProviderIds == @[JsPlaywrightProviderId]
    check formResponse.catalogs[0].items.len == 3
    check formResponse.catalogs[0].items[0].file == "tests/form.spec.ts"

  test "locateTests forwards Playwright JSON diagnostics":
    let provider = newJsPlaywrightM1Provider()
    let tempRoot = getTempDir() / ("ct-playwright-bad-json-" &
      $getCurrentProcessId())
    createDir(tempRoot / ".ct-test")
    try:
      writeFile(tempRoot / "playwright.config.ts", "export default {};\n")
      writeFile(tempRoot / PlaywrightJsonDiscoveryFile, "{")
      let located = provider.provider.locateTests(
        tempRoot,
        tempRoot / "tests/missing.spec.ts")
      check located.value.len == 0
      check located.diagnostics.len == 1
      check located.diagnostics[0].message.contains(
        "failed to parse Playwright JSON")
    finally:
      removeDir(tempRoot)

  test "builds file batch commands with workers pinned to one":
    check buildPlaywrightCommand(playwrightRoot(), homeSpec(), pcsFile) ==
      @["npx", "--no-install", "playwright", "test", "tests/home.spec.ts",
        "--workers=1", "--reporter=json"]
    check buildPlaywrightCommand(playwrightRoot(), formSpec(), pcsFile,
        listOnly = true) ==
      @["npx", "--no-install", "playwright", "test", "tests/form.spec.ts",
        "--workers=1", "--list", "--reporter=json"]
    check buildPlaywrightCommand(playwrightRoot(), "", pcsProject) ==
      @["npx", "--no-install", "playwright", "test", "--workers=1",
        "--reporter=json"]

  test "playwright_batches_by_file_and_reports_per_test":
    let parsed = parsePlaywrightResultsJson(playwrightRoot(), resultsJson(),
        "m8-fixture-run")
    if parsed.diagnostics.len > 0:
      checkpoint($parsed.diagnostics)
    check parsed.diagnostics.len == 0
    let events = parsed.value
    check events.eventsOfKind(tekRunStarted).len == 1
    check events.eventsOfKind(tekTestStarted).len == 5
    check events.eventsOfKind(tekTestFinished).len == 5
    check events.eventsOfKind(tekFailure).len == 1
    check events.eventsOfKind(tekRunFinished)[0].status.get == tsFailed
    check events.finishedBySelector(HomeSelector).status.get == tsPassed
    check events.finishedBySelector(FailingSelector).status.get == tsFailed
    check events.finishedBySelector(
      "tests/form.spec.ts::form flow > skips optional path").status.get ==
        tsSkipped
    check events.eventsOfKind(tekOutput).len == 2
    for event in events:
      check event.validateEvent.valid

  test "recording capability remains unsupported with explicit diagnostic":
    let provider = newJsPlaywrightM1Provider()
    let recordResult = provider.provider.record(TestScope(
      kind: tskFile,
      projectRoot: playwrightRoot(),
      file: homeSpec(),
      selector: "tests/home.spec.ts"))
    check recordResult.value.len == 0
    check recordResult.diagnostics.len == 1
    check recordResult.diagnostics[0].message.contains(
      "browser trace recording is not advertised in M8")

  test "CLI JSON discovers Playwright provider from fixture output":
    let executable = compileCtTestBinary("ct-test-m8-cli")
    let output = execProcess(
      executable,
      args = @["test", "discover", "--file", homeSpec(), "--json"],
      options = {poUsePath},
      workingDir = playwrightRoot())
    let node = parseJson(output)
    check node["schemaVersion"].getInt == 1
    check node["catalogs"].len == 1
    check node["catalogs"][0]["provider"]["id"].getStr ==
      JsPlaywrightProviderId
    check node["catalogs"][0]["items"].len == 2

# ---------------------------------------------------------------------------
# Detection routes, report shapes and the npx command line
# ---------------------------------------------------------------------------

proc scratchDir(name: string): string =
  ## A fresh, empty directory for one test; the caller removes it.
  result = getTempDir() / (name & "-" & $getCurrentProcessId())
  removeDir(result)
  createDir(result)

proc pathWithout(executable: string): string =
  ## The current ``PATH`` with every directory that provides ``executable``
  ## removed, so a test can pin what happens when it is missing without also
  ## taking ``sh`` away from the provider.
  var kept: seq[string] = @[]
  for dir in getEnv("PATH").split(PathSep):
    if dir.len > 0 and fileExists(dir / executable):
      continue
    kept.add dir
  kept.join($PathSep)

template withPathEnv(value: string; body: untyped) =
  ## Run ``body`` with ``PATH`` replaced and restore it afterwards. A template,
  ## not a proc, so the ``check``s in ``body`` stay inside the calling ``test``
  ## (a ``check`` in a plain proc reports but does not fail the case).
  let savedPath = getEnv("PATH")
  putEnv("PATH", value)
  try:
    body
  finally:
    putEnv("PATH", savedPath)

proc writeFakeNpx(binDir, argsFile, listJson, resultsJson: string) =
  ## A stand-in ``npx`` that writes the argv it received to ``argsFile`` (one
  ## argument per line) and answers like Playwright's JSON reporter: the
  ## listing when it is given ``--list``, otherwise a results report with exit
  ## code 1, which is how Playwright exits when a test failed.
  createDir(binDir)
  let
    listFile = binDir / "list.json"
    resultsFile = binDir / "results.json"
    npx = binDir / "npx"
  writeFile(listFile, listJson)
  writeFile(resultsFile, resultsJson)
  writeFile(npx,
    "#!/bin/sh\n" &
    "printf '%s\\n' \"$@\" > " & quoteShell(argsFile) & "\n" &
    "for arg in \"$@\"; do\n" &
    "  if [ \"$arg\" = --list ]; then\n" &
    "    cat " & quoteShell(listFile) & "\n" &
    "    exit 0\n" &
    "  fi\n" &
    "done\n" &
    "cat " & quoteShell(resultsFile) & "\n" &
    "exit 1\n")
  setFilePermissions(npx, {fpUserExec, fpUserRead, fpUserWrite})

proc takeRecordedArgs(argsFile: string): seq[string] =
  ## The argv the fake ``npx`` last received, or ``@[]`` when it was not
  ## invoked. The file is removed so the next call starts from nothing.
  if not fileExists(argsFile):
    return @[]
  for line in readFile(argsFile).splitLines:
    if line.len > 0:
      result.add line
  removeFile(argsFile)

const
  NestedDescribeReport = """{
  "suites": [
    {
      "title": "tests/cart.spec.ts",
      "file": "tests/cart.spec.ts",
      "line": 0,
      "column": 0,
      "specs": [],
      "suites": [
        {
          "title": "cart",
          "specs": [
            {
              "title": "adds an item",
              "file": "tests/cart.spec.ts",
              "line": 4,
              "column": 7,
              "tags": [],
              "tests": [
                {
                  "projectName": "chromium",
                  "expectedStatus": "passed",
                  "status": "expected",
                  "results": [{ "status": "passed", "duration": 12 }]
                }
              ]
            }
          ],
          "suites": [
            {
              "title": "checkout",
              "specs": [
                {
                  "title": "rejects an empty cart",
                  "file": "tests/cart.spec.ts",
                  "line": 9,
                  "column": 9,
                  "tags": [],
                  "tests": [
                    {
                      "projectName": "chromium",
                      "expectedStatus": "passed",
                      "status": "unexpected",
                      "results": [
                        {
                          "status": "failed",
                          "duration": 30,
                          "error": { "message": "Error: cart was empty" }
                        }
                      ]
                    }
                  ]
                }
              ]
            }
          ]
        }
      ]
    }
  ]
}"""

  LoginListReport = """{
  "config": { "workers": 1, "projects": [{ "name": "chromium" }] },
  "suites": [
    {
      "title": "tests/login.spec.ts",
      "file": "tests/login.spec.ts",
      "line": 0,
      "column": 0,
      "specs": [
        {
          "title": "accepts a valid password",
          "file": "tests/login.spec.ts",
          "line": 3,
          "column": 5,
          "tags": [],
          "tests": [{ "projectName": "chromium", "expectedStatus": "passed" }],
          "titlePath": ["login", "accepts a valid password"]
        },
        {
          "title": "rejects a wrong password",
          "file": "tests/login.spec.ts",
          "line": 8,
          "column": 5,
          "tags": [],
          "tests": [{ "projectName": "chromium", "expectedStatus": "passed" }],
          "titlePath": ["login", "rejects a wrong password"]
        }
      ]
    }
  ]
}"""

  LoginResultsReport = """{
  "config": { "workers": 1, "projects": [{ "name": "chromium" }] },
  "suites": [
    {
      "title": "tests/login.spec.ts",
      "file": "tests/login.spec.ts",
      "line": 0,
      "column": 0,
      "specs": [
        {
          "title": "accepts a valid password",
          "file": "tests/login.spec.ts",
          "line": 3,
          "column": 5,
          "tags": [],
          "tests": [
            {
              "projectName": "chromium",
              "expectedStatus": "passed",
              "status": "expected",
              "results": [
                {
                  "status": "passed",
                  "duration": 15,
                  "stdout": [{ "text": "logged in\n" }],
                  "stderr": []
                }
              ]
            }
          ],
          "titlePath": ["login", "accepts a valid password"]
        },
        {
          "title": "rejects a wrong password",
          "file": "tests/login.spec.ts",
          "line": 8,
          "column": 5,
          "tags": [],
          "tests": [
            {
              "projectName": "chromium",
              "expectedStatus": "passed",
              "status": "unexpected",
              "results": [
                {
                  "status": "failed",
                  "duration": 40,
                  "stdout": [],
                  "stderr": [],
                  "error": { "message": "Error: no error banner was shown" }
                }
              ]
            }
          ],
          "titlePath": ["login", "rejects a wrong password"]
        }
      ]
    }
  ]
}"""

suite "ct-test M8 Playwright provider: detection, report shapes and npx":
  test "detects Playwright from a wrapped test script or a lone config file":
    ## Detection has three independent routes: a dependency, a package.json
    ## script that runs `playwright test` ANYWHERE in its command (projects
    ## wrap it as `npx playwright test`, `cross-env CI=1 playwright test`, …),
    ## and a `playwright.config.*` file with no package.json at all (a
    ## globally installed runner). package.json and tsconfig.json by
    ## themselves are not Playwright markers.
    let root = scratchDir("ct-playwright-detect")
    defer: removeDir(root)

    createDir(root / "wrapped-script")
    writeFile(root / "wrapped-script/package.json",
      """{"name": "e2e", "private": true,
  "scripts": {"e2e": "npx playwright test --project=chromium"}}""")
    check hasPlaywrightProject(root / "wrapped-script")
    check newJsPlaywrightM1Provider().provider.detect(
      root / "wrapped-script").value

    createDir(root / "config-only")
    writeFile(root / "config-only/playwright.config.mjs",
      "export default { testDir: './tests' };\n")
    check hasPlaywrightProject(root / "config-only")
    check newJsPlaywrightM1Provider().provider.detect(
      root / "config-only").value

    createDir(root / "plain")
    writeFile(root / "plain/package.json",
      """{"name": "plain", "private": true,
  "scripts": {"test": "node --test"}}""")
    writeFile(root / "plain/tsconfig.json", "{}\n")
    check not hasPlaywrightProject(root / "plain")

  test "describe blocks nest into selectors discovery and results agree on":
    ## Playwright's JSON reporter nests a file's describe blocks as child
    ## suites of the file's suite. The file suite's title (the path) is not
    ## part of a test's name; each describe block's title is. Discovery and
    ## the results parser must name tests identically, or a run reports
    ## results under ids that name no discovered test. Items come straight
    ## from the framework's own report, so they are exact, framework-located
    ## cases and never stale.
    let catalog = parsePlaywrightCatalogJson(playwrightRoot(),
        NestedDescribeReport)
    check catalog.diagnostics.len == 0
    check catalog.value.items.mapIt(it.selector) == @[
      "tests/cart.spec.ts::cart > adds an item",
      "tests/cart.spec.ts::cart > checkout > rejects an empty cart"]
    check catalog.value.validateCatalog.valid
    let adds = catalog.value.items[0]
    let rejects = catalog.value.items[1]
    check adds.name == "adds an item"
    check rejects.name == "rejects an empty cart"
    check rejects.range.startLine == 9
    check rejects.range.startColumn == 9
    for item in catalog.value.items:
      check item.kind == tikCase
      check item.file == "tests/cart.spec.ts"
      check "project:chromium" in item.tags
      check item.location.source == lskFramework
      check item.location.confidence == lcExact
      check not item.stale
      check item.staleReason == ""

    let results = parsePlaywrightResultsJson(playwrightRoot(),
        NestedDescribeReport, "nested-describe-run")
    check results.diagnostics.len == 0
    let finished = results.value.eventsOfKind(tekTestFinished)
    check finished.mapIt(it.testId) == @[adds.id, rejects.id]
    check finished.mapIt(it.status.get) == @[tsPassed, tsFailed]
    let failures = results.value.eventsOfKind(tekFailure)
    check failures.len == 1
    check failures[0].testId == rejects.id
    check failures[0].message == "Error: cart was empty"
    for event in results.value:
      check event.validateEvent.valid

  test "a report without suites, or a spec without tests, is not misread":
    ## A report with no `suites` array (absent, or not a list) is named as
    ## such rather than surfacing as a generic parse failure. A spec that
    ## carries no test entries has no result to report, so it is errored
    ## rather than passed or dropped, and it does not sink the rest of the
    ## report: the spec after it is still parsed.
    for raw in ["""{"config": {}, "errors": []}""",
        """{"suites": {"title": "not a list"}}"""]:
      checkpoint(raw)
      let parsed = parsePlaywrightResultsJson(playwrightRoot(), raw,
          "no-suites-run")
      check parsed.diagnostics.len == 1
      check parsed.diagnostics[0].severity == dsError
      check parsed.diagnostics[0].message ==
        "Playwright results JSON did not contain a suites array"
      check parsed.value.eventsOfKind(tekRunStarted).len == 1
      check parsed.value.eventsOfKind(tekTestStarted).len == 0
      check parsed.value.eventsOfKind(tekRunFinished).len == 1

    let untested = parsePlaywrightResultsJson(playwrightRoot(), """{
  "suites": [
    {
      "title": "tests/a.spec.ts",
      "file": "tests/a.spec.ts",
      "specs": [
        { "title": "never ran", "file": "tests/a.spec.ts",
          "line": 3, "column": 5 },
        { "title": "ran", "file": "tests/a.spec.ts", "line": 7, "column": 5,
          "tests": [
            { "projectName": "chromium", "status": "expected",
              "results": [{ "status": "passed", "duration": 4 }] }
          ] }
      ]
    }
  ]
}""", "untested-run")
    check untested.diagnostics.len == 0
    let finished = untested.value.eventsOfKind(tekTestFinished)
    check finished.mapIt(it.status.get) == @[tsErrored, tsPassed]
    check untested.value.eventsOfKind(tekFailure).len == 1
    check untested.value.eventsOfKind(tekRunFinished)[0].status.get ==
      tsFailed

  test "discovery lists and runs execute through npx with the JSON reporter":
    ## Without a checked-in listing, discovery asks Playwright itself:
    ## `npx --no-install playwright test [file] --workers=1 --list
    ## --reporter=json` from the project root, where `--list` is what keeps
    ## discovery from running the browsers; a run is the same command without
    ## `--list`, and a non-zero exit with a parsed report is a warning, not a
    ## lost run. With no npx on PATH both say so up front instead of handing
    ## the shell's "not found" to the JSON parser. A stand-in npx records the
    ## exact argv, so nothing here needs Playwright or a browser.
    let sandbox = scratchDir("ct-playwright-npx")
    defer: removeDir(sandbox)
    let
      project = sandbox / "project"
      loginSpec = project / "tests/login.spec.ts"
      binDir = sandbox / "bin"
      argsFile = sandbox / "npx-args.txt"
    createDir(project / "tests")
    writeFile(project / "playwright.config.ts", "export default {};\n")
    writeFile(loginSpec, "import { test } from '@playwright/test';\n")
    writeFakeNpx(binDir, argsFile, LoginListReport, LoginResultsReport)
    let provider = newJsPlaywrightM1Provider().provider

    withPathEnv(binDir & PathSep & getEnv("PATH")):
      let listed = provider.discoverProject(project)
      check takeRecordedArgs(argsFile) == @["--no-install", "playwright",
        "test", "--workers=1", "--list", "--reporter=json"]
      check listed.diagnostics.len == 0
      check listed.value.items.mapIt(it.selector) == @[
        "tests/login.spec.ts::login > accepts a valid password",
        "tests/login.spec.ts::login > rejects a wrong password"]

      let fileListed = provider.discoverFile(project, loginSpec)
      check takeRecordedArgs(argsFile) == @["--no-install", "playwright",
        "test", "tests/login.spec.ts", "--workers=1", "--list",
        "--reporter=json"]
      check fileListed.diagnostics.len == 0
      check fileListed.value.items.len == 2

      let ran = provider.run(TestScope(kind: tskFile, projectRoot: project,
          file: loginSpec, selector: "tests/login.spec.ts"))
      check takeRecordedArgs(argsFile) == @["--no-install", "playwright",
        "test", "tests/login.spec.ts", "--workers=1", "--reporter=json"]
      check ran.diagnostics.len == 1
      check ran.diagnostics[0].severity == dsWarning
      check ran.diagnostics[0].message.contains("exited with code 1")
      let finished = ran.value.eventsOfKind(tekTestFinished)
      check finished.mapIt(it.testId) ==
        listed.value.items.mapIt(it.id)
      check finished.mapIt(it.status.get) == @[tsPassed, tsFailed]
      check ran.value.eventsOfKind(tekRunFinished)[0].status.get == tsFailed

    withPathEnv(pathWithout("npx")):
      let listed = provider.discoverProject(project)
      check listed.value.items.len == 0
      check listed.diagnostics.len == 1
      check listed.diagnostics[0].message.contains(
        "Playwright discovery requires Node.js/npx")
      let ran = provider.run(TestScope(kind: tskFile, projectRoot: project,
          file: loginSpec, selector: "tests/login.spec.ts"))
      check ran.value.len == 0
      check ran.diagnostics.len == 1
      check ran.diagnostics[0].severity == dsError
      check ran.diagnostics[0].message.contains(
        "Playwright execution requires Node.js/npx")
      check takeRecordedArgs(argsFile).len == 0
