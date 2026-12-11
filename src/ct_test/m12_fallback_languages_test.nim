import std/[json, options, os, osproc, sequtils, strutils, unittest]

import contracts
import ct_test
import discovery
import frameworks/ada_fallback
import frameworks/assembly_fallback
import frameworks/fortran_fallback
import frameworks/julia_fallback
import frameworks/lean_fallback
import frameworks/m12_fallback_common
import frameworks/native_m11_common
import frameworks/odin_fallback
import frameworks/pascal_fallback
import frameworks/v_fallback

type
  FallbackFixture = object
    name: string
    root: string
    file: string
    expectedOutput: string
    spec: M12FallbackSpec
    provider: M1Provider

proc fixtureRoot(name: string): string =
  getCurrentDir() / "src/ct_test/fixtures" / name

proc fixtures(): seq[FallbackFixture] =
  @[
    FallbackFixture(name: "Pascal", root: fixtureRoot("m12_pascal_project"),
      file: fixtureRoot("m12_pascal_project") / "tests/test_calculator.pas",
      expectedOutput: "pascal fixture passed", spec: pascalSpec(),
      provider: newPascalFallbackM1Provider()),
    FallbackFixture(name: "Fortran", root: fixtureRoot("m12_fortran_project"),
      file: fixtureRoot("m12_fortran_project") / "tests/test_calculator.f90",
      expectedOutput: "fortran fixture passed", spec: fortranSpec(),
      provider: newFortranFallbackM1Provider()),
    FallbackFixture(name: "Ada", root: fixtureRoot("m12_ada_project"),
      file: fixtureRoot("m12_ada_project") / "tests/test_calculator.adb",
      expectedOutput: "ada fixture passed", spec: adaSpec(),
      provider: newAdaFallbackM1Provider()),
    FallbackFixture(name: "Odin", root: fixtureRoot("m12_odin_project"),
      file: fixtureRoot("m12_odin_project") / "main.odin",
      expectedOutput: "odin fixture passed", spec: odinSpec(),
      provider: newOdinFallbackM1Provider()),
    FallbackFixture(name: "V", root: fixtureRoot("m12_v_project"),
      file: fixtureRoot("m12_v_project") / "tests/test_calculator.v",
      expectedOutput: "v fixture passed", spec: vSpec(),
      provider: newVFallbackM1Provider()),
    FallbackFixture(name: "Lean", root: fixtureRoot("m12_lean_project"),
      file: fixtureRoot("m12_lean_project") / "Main.lean",
      expectedOutput: "lean fixture passed", spec: leanSpec(),
      provider: newLeanFallbackM1Provider()),
    FallbackFixture(name: "Julia", root: fixtureRoot("m12_julia_project"),
      file: fixtureRoot("m12_julia_project") / "test/runtests.jl",
      expectedOutput: "julia fixture passed", spec: juliaSpec(),
      provider: newJuliaFallbackM1Provider()),
    FallbackFixture(name: "Assembly", root: fixtureRoot("m12_assembly_project"),
      file: fixtureRoot("m12_assembly_project") / "hello.S",
      expectedOutput: "assembly fixture passed", spec: assemblySpec(),
      provider: newAssemblyFallbackM1Provider())
  ]

proc itemBySelector(catalog: TestCatalog; selector: string): TestItem =
  for item in catalog.items:
    if item.selector == selector:
      return item
  raise newException(ValueError, "missing selector: " & selector)

proc eventsOfKind(events: seq[TestEvent]; kind: TestEventKind): seq[TestEvent] =
  for event in events:
    if event.kind == kind:
      result.add event

proc toolOrNixAvailable(spec: M12FallbackSpec): bool =
  toolAvailable(spec.runTool)

proc checkNonEmptyCtArtifact(events: seq[TestEvent]; label: string): string =
  let created = events.eventsOfKind(tekRecordingCreated)
  check created.len == 1
  if created.len == 0 or created[0].trace.isNone:
    return ""
  let trace = created[0].trace.get
  let path = trace.path / (trace.recordingId & ".ct")
  checkpoint(label & " .ct artifact: " & path)
  check fileExists(path)
  if fileExists(path):
    check getFileSize(path) > 0
  path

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

suite "ct-test M12 fallback language providers":
  putEnv("CODETRACER_CT_TEST_DISABLE_NIX_FALLBACK", "1")

  test "fallback_languages_have_clear_capabilities":
    for fixture in fixtures():
      let catalog = fixture.provider.provider.discoverFile(fixture.root,
          fixture.file).value
      check catalog.provider.id == fixture.spec.providerId
      check catalog.provider.capabilities.canDiscoverProject
      check catalog.provider.capabilities.canDiscoverFile
      check catalog.provider.capabilities.canLocateTests
      check catalog.provider.capabilities.canRunProject
      check catalog.provider.capabilities.canRunFile
      check not catalog.provider.capabilities.canRunSingle
      check not catalog.provider.capabilities.canRecordProject
      check catalog.provider.capabilities.canRecordFile ==
        fixture.spec.canRecordFile
      check not catalog.provider.capabilities.canRecordSingle
      check catalog.provider.capabilities.canMapTraceEntryPoints ==
        fixture.spec.canRecordFile
      check not catalog.provider.capabilities.emitsStructuredEvents
      check catalog.items.len == 1
      check catalog.items[0].location.source == lskFallback
      let validation = catalog.validateCatalog
      checkpoint(fixture.name & ": " & $validation.errors)
      check validation.valid

      let single = fixture.provider.provider.run(TestScope(kind: tskSingle,
          projectRoot: fixture.root, file: fixture.file,
          selector: catalog.items[0].selector, testId: catalog.items[0].id))
      check single.value.len == 0
      check single.diagnostics.len == 1
      check single.diagnostics[0].message.contains("does not advertise")

  test "M12 fixture discovery finds one file-level item per language":
    for fixture in fixtures():
      let detected = fixture.provider.provider.detect(fixture.root)
      check detected.value
      let projectCatalog = fixture.provider.provider.discoverProject(
          fixture.root).value
      let fileCatalog = fixture.provider.provider.discoverFile(fixture.root,
          fixture.file).value
      check projectCatalog.items.len >= 1
      check fileCatalog.items.len == 1
      check projectCatalog.itemBySelector(normalizedRelative(fixture.root,
          fixture.file)).id == fileCatalog.items[0].id

  test "M12 fixture file run produces output or honest missing-tool diagnostic":
    for fixture in fixtures():
      let catalog = fixture.provider.provider.discoverFile(fixture.root,
          fixture.file).value
      let item = catalog.items[0]
      let runResult = fixture.provider.provider.run(TestScope(kind: tskFile,
          projectRoot: fixture.root, file: fixture.file, selector: item.selector,
          testId: item.id))
      if toolOrNixAvailable(fixture.spec):
        if runResult.diagnostics.len > 0:
          checkpoint(fixture.name & " diagnostics: " & $runResult.diagnostics)
          checkpoint(fixture.name & " events: " & $runResult.value)
        check runResult.diagnostics.len == 0
        check runResult.value.eventsOfKind(tekTestFinished)[0].status.get ==
          tsPassed
        let outputEvents = runResult.value.eventsOfKind(tekOutput)
        check outputEvents.len > 0
        if outputEvents.len > 0:
          check fixture.expectedOutput in outputEvents[0].output
        for event in runResult.value:
          check event.validateEvent.valid
      else:
        check runResult.value.len == 0
        check runResult.diagnostics.len == 1
        check runResult.diagnostics[0].message.contains(
            fixture.spec.runTool & " is required")

  test "M12 file recording creates traces when prerequisites are available":
    for fixture in fixtures():
      let catalog = fixture.provider.provider.discoverFile(fixture.root,
          fixture.file).value
      let item = catalog.items[0]
      let recordResult = fixture.provider.provider.record(TestScope(
          kind: tskFile, projectRoot: fixture.root, file: fixture.file,
          selector: item.selector, testId: item.id))
      if fixture.spec.canRecordFile and toolOrNixAvailable(fixture.spec) and
          nativeRecorderPrefix().len > 0:
        if recordResult.diagnostics.len > 0:
          checkpoint(fixture.name & " diagnostics: " & $recordResult.diagnostics)
          checkpoint(fixture.name & " events: " & $recordResult.value)
        check recordResult.diagnostics.len == 0
        discard checkNonEmptyCtArtifact(recordResult.value, fixture.name)
        for event in recordResult.value:
          check event.validateEvent.valid
      else:
        check recordResult.value.len == 0
        check recordResult.diagnostics.len == 1
        let message = recordResult.diagnostics[0].message
        check message.contains("does not advertise file-level recording") or
          message.contains("is required") or
          message.contains("ct-mcr native recorder is required")

  test "a failing M12 fixture finishes as failed rather than reporting nothing":
    ## THE REGRESSION, at the M12 fallback seam. `runShellCommand`'s failure
    ## branch emitted `tekFailure` + `tekRunFinished` and no `tekTestFinished`
    ## — and `tekTestFinished` is the only kind `run_orchestration.summarize`
    ## and `certificate_issuance.recordUnitResult` count. A workspace of M12
    ## fixtures that all failed therefore reported `executed 0, failed 0` and
    ## took the "nothing executed" verdict (exit 2) instead of "failed"
    ## (exit 1), which is a real failure reported as an absence.
    ##
    ## Grounded in test-certificates-spec Standard.md §3.1 (`passed` is the
    ## only value supporting a positive claim) and §8 (a producer must not
    ## claim targets that did not run): the fix must make the failing unit
    ## COUNT as failed, and must not make it disappear.
    ##
    ## Pascal is the vehicle because `fpc` is in the dev shell and the fixture
    ## is a single self-contained program: `halt(3)` is a non-zero exit from
    ## the test itself, not a broken toolchain. On a host without `fpc` the
    ## provider's own missing-tool contract is asserted instead — the same
    ## either/or the fixture-run case above uses, so this never passes silently
    ## on a machine that could not run anything.
    let spec = pascalSpec()
    let root = getTempDir() / ("ct-m12-pascal-failing-" &
        $getCurrentProcessId())
    removeDir(root)
    createDir(root / "tests")
    defer: removeDir(root)
    # The project marker keeps the scratch tree discoverable the same way the
    # checked-in fixture is; scratch rather than checked-in because the
    # discovery case above pins the fixture directories' exact item counts.
    writeFile(root / "m12-pascal.fixture", "")
    let file = root / "tests" / "test_failing.pas"
    writeFile(file, """
program TestFailing;

begin
  writeln('pascal fixture about to fail');
  halt(3);
end.
""")

    let provider = newPascalFallbackM1Provider()
    let runResult = provider.provider.run(TestScope(kind: tskFile,
        projectRoot: root, file: file,
        selector: normalizedRelative(root, file)))

    if not toolOrNixAvailable(spec):
      check runResult.value.len == 0
      check runResult.diagnostics.len == 1
      check runResult.diagnostics[0].message.contains(
          spec.runTool & " is required")
    else:
      # The failure is reported in BOTH registers, and neither substitutes for
      # the other: a diagnostic a human reads, and the finished event the
      # counters read.
      check runResult.diagnostics.len == 1
      check runResult.diagnostics[0].severity == dsError
      check runResult.diagnostics[0].message.contains(
          "fallback execution failed with exit code 3")

      let failures = runResult.value.eventsOfKind(tekFailure)
      check failures.len == 1
      if failures.len == 1:
        check failures[0].status.get == tsFailed
        check failures[0].message.contains("fallback command exited with 3")

      let finished = runResult.value.eventsOfKind(tekTestFinished)
      check finished.len == 1
      if finished.len == 1:
        check finished[0].status.get == tsFailed

      let runFinished = runResult.value.eventsOfKind(tekRunFinished)
      check runFinished.len == 1
      if runFinished.len == 1:
        check runFinished[0].status.get == tsFailed

      for event in runResult.value:
        check event.validateEvent.valid

  test "default CLI JSON includes M12 providers":
    let executable = compileCtTestBinary("ct-test-m12-cli")
    let output = execProcess(executable,
      args = @["test", "discover", "--file",
          fixtureRoot("m12_julia_project") / "test/runtests.jl", "--json"],
      options = {poUsePath},
      workingDir = fixtureRoot("m12_julia_project"))
    let node = parseJson(output)
    let ids = node["catalogs"].getElems.mapIt(it["provider"]["id"].getStr)
    check "julia-fallback" in ids

  test "an M12 project is claimed by its marker or sources, nothing else":
    ## Pins the claim rule every M12 fallback provider shares
    ## (`hasProjectMarker`, `hasSupportedExtension`, `sourceFiles`): a
    ## directory belongs to a fallback language only when it holds that
    ## language's fixture marker or one of its source files, and only those
    ## source files become catalog items. Never a file of another language,
    ## and never one under the language's ignored build directories: `obj/`
    ## is where gnatmake leaves its binder output for Ada. All eight fallback
    ## providers take part in every `discover --workspace`, so a rule that
    ## claimed any directory, or any file, would put every one of them into
    ## every workspace's catalog.
    let spec = adaSpec()
    let provider = newAdaFallbackM1Provider()
    let base = getTempDir() / ("ct-m12-claims-" & $getCurrentProcessId())
    removeDir(base)
    defer: removeDir(base)

    # Three roots, each written in full before it is first discovered:
    # discovery memoizes a root's file set, so a root must not change between
    # two discoveries of it.
    let foreign = base / "foreign"
    createDir(foreign / "docs")
    writeFile(foreign / "README.md", "# not an Ada project\n")
    writeFile(foreign / "docs" / "notes.txt", "plain text\n")

    let marked = base / "marked"
    createDir(marked)
    writeFile(marked / "m12-ada.fixture", "")

    let sources = base / "sources"
    createDir(sources / "tests")
    createDir(sources / "obj")
    writeFile(sources / "tests" / "test_calculator.adb",
      "procedure Test_Calculator is begin null; end Test_Calculator;\n")
    writeFile(sources / "tests" / "calculator.ADS",
      "package Calculator is end Calculator;\n")
    writeFile(sources / "obj" / "b~test_calculator.adb", "-- gnatbind output\n")
    writeFile(sources / "README.md", "# Ada sources\n")

    # Neither the marker nor an Ada source: not claimed, nothing discovered …
    check not hasProjectMarker(foreign, spec.projectMarkers)
    check spec.sourceFiles(foreign).len == 0
    check not provider.provider.detect(foreign).value
    check provider.provider.discoverProject(foreign).value.items.len == 0
    # … and a file of another language is refused by name, with the reason.
    check not spec.hasSupportedExtension(foreign / "README.md")
    let refused = provider.provider.discoverFile(foreign, foreign / "README.md")
    check refused.value.items.len == 0
    check refused.diagnostics.len == 1
    if refused.diagnostics.len == 1:
      check refused.diagnostics[0].severity == dsWarning
      check refused.diagnostics[0].message.contains(
        "not a supported ada fixture source file")

    # The marker alone claims the directory, with nothing in it to run yet.
    check hasProjectMarker(marked, spec.projectMarkers)
    check provider.provider.detect(marked).value
    check provider.provider.discoverProject(marked).value.items.len == 0

    # Without the marker, the sources claim it. Extensions match whatever
    # their case, and nothing under `obj/` is a test.
    check not hasProjectMarker(sources, spec.projectMarkers)
    check provider.provider.detect(sources).value
    check spec.sourceFiles(sources).mapIt(normalizedRelative(sources, it)) ==
      @["tests/calculator.ADS", "tests/test_calculator.adb"]
    check provider.provider.discoverProject(sources).value.items.mapIt(
      it.selector) == @["tests/calculator.ADS", "tests/test_calculator.adb"]

  test "a fixture that fails to BUILD for recording is that unit's failure":
    ## Pascal (like Fortran, Ada and assembly) builds its fixture before it
    ## records it, outside the recording. A build that fails must come back
    ## as an error diagnostic plus ONE `tekFailure` that carries the
    ## compiler's output and names the unit: the scope's test id when the
    ## caller gave one, otherwise its selector, which is the fallback every
    ## other event of a run uses. A caller that addressed the unit by
    ## selector alone must still be able to attach the failure to it.
    ##
    ## `fpc` is a stub that always fails, put first on PATH: a failing build
    ## is the outcome under test, which no working compiler produces on
    ## demand, and the stub keeps the case independent of whether Free Pascal
    ## is installed. Recording never starts, so no recorder is needed either.
    let spec = pascalSpec()
    let base = getTempDir() / ("ct-m12-pascal-build-fails-" &
        $getCurrentProcessId())
    let root = base / "project"
    let stubBin = base / "stub-bin"
    removeDir(base)
    createDir(root / "tests")
    createDir(stubBin)
    let file = root / "tests" / "test_broken.pas"
    let originalPath = getEnv("PATH")
    defer:
      putEnv("PATH", originalPath)
      removeDir(base)
      # The provider's own scratch build directory, created before the build.
      removeDir(tempExecutable("ct-m12-pascal", file) & "-build")
    writeFile(root / "m12-pascal.fixture", "")
    writeFile(file,
      "program TestBroken;\nbegin\n  writeln('never built');\nend.\n")
    let stubCompiler = stubBin / spec.runTool
    writeFile(stubCompiler, "#!/bin/sh\n" &
      "printf 'Fatal: stub compiler refuses %s\\n' \"$*\" >&2\nexit 1\n")
    setFilePermissions(stubCompiler, {fpUserExec, fpUserRead, fpUserWrite})
    putEnv("PATH", stubBin & PathSep & originalPath)

    let provider = newPascalFallbackM1Provider()
    let selector = normalizedRelative(root, file)
    for testId in ["", "pascal-unit-7"]:
      checkpoint("scope testId: '" & testId & "'")
      let recordResult = provider.provider.record(TestScope(kind: tskFile,
          projectRoot: root, file: file, selector: selector, testId: testId))
      check recordResult.diagnostics.len == 1
      if recordResult.diagnostics.len == 1:
        check recordResult.diagnostics[0].severity == dsError
        check recordResult.diagnostics[0].message.contains(
          "Pascal fixture build failed with exit code 1")
      check recordResult.value.len == 1
      if recordResult.value.len == 1:
        let failure = recordResult.value[0]
        check failure.kind == tekFailure
        check failure.status.get == tsFailed
        check failure.testId == (if testId.len > 0: testId else: selector)
        check failure.output.contains("stub compiler refuses")
        check failure.validateEvent.valid
