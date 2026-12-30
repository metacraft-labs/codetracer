import std/[algorithm, options, os, osproc, sequtils, strutils, tables, times]

import ../contracts
import ../discovery
import native_m11_common
import ../process_exec

type
  M12FallbackSpec* = object
    providerId*: string
    language*: string
    framework*: string
    displayName*: string
    version*: string
    fileExtensions*: seq[string]
    projectMarkers*: seq[string]
    ignoredDirs*: seq[string]
    runTool*: string
    nixPackages*: seq[string]
    canRecordFile*: bool
    fileCommand*: proc(projectRoot, filePath: string): string {.gcsafe.}
    projectCommand*: proc(projectRoot: string): string {.gcsafe.}
    entryPointDetail*: string
    limitations*: string

proc normalizedRelative*(projectRoot, filePath: string): string =
  relativePath(filePath, projectRoot).replace("\\", "/")

proc shellQuote*(value: string): string =
  quoteShell(value)

proc tempExecutable*(prefix, filePath: string): string =
  let parsed = splitFile(filePath)
  getTempDir() / (prefix & "-" & parsed.name & "-" & $getCurrentProcessId())

proc providerCapabilities*(spec: M12FallbackSpec): TestCapabilities =
  TestCapabilities(
    canDiscoverProject: true,
    canDiscoverFile: true,
    canLocateTests: true,
    canRunProject: true,
    canRunFile: true,
    canRunSingle: false,
    canRecordProject: false,
    canRecordFile: spec.canRecordFile,
    canRecordSingle: false,
    canCapturePerTestOutput: false,
    canMapTraceEntryPoints: spec.canRecordFile,
    emitsStructuredEvents: false)

proc providerInfo*(spec: M12FallbackSpec): TestProviderInfo =
  TestProviderInfo(
    id: spec.providerId,
    language: spec.language,
    framework: spec.framework,
    displayName: spec.displayName,
    version: spec.version,
    capabilities: providerCapabilities(spec))

proc hasProjectMarker*(projectRoot: string; markers: seq[string]): bool =
  if not dirExists(projectRoot):
    return false
  for marker in markers:
    if fileExists(projectRoot / marker) or dirExists(projectRoot / marker):
      return true
  false

proc hasSupportedExtension*(spec: M12FallbackSpec; path: string): bool =
  let ext = splitFile(path).ext.toLowerAscii
  for candidate in spec.fileExtensions:
    if ext == candidate.toLowerAscii:
      return true
  false

proc isIgnored(spec: M12FallbackSpec; projectRoot, path: string): bool =
  let rel = normalizedRelative(projectRoot, path)
  for ignored in spec.ignoredDirs:
    if rel == ignored or rel.startsWith(ignored.strip(chars = {'/'}) & "/"):
      return true
  false

proc sourceFiles*(spec: M12FallbackSpec; projectRoot: string): seq[string] =
  if not dirExists(projectRoot):
    return @[]
  for path in walkWorkspaceFiles(projectRoot):
    if fileExists(path) and spec.hasSupportedExtension(path) and
        not spec.isIgnored(projectRoot, path):
      result.add path
  result.sort(system.cmp[string])

proc hasSourceProject*(spec: M12FallbackSpec; projectRoot: string): bool =
  hasProjectMarker(projectRoot, spec.projectMarkers) or
    spec.sourceFiles(projectRoot).len > 0

proc m12NixAvailable*(): bool =
  getEnv("CODETRACER_CT_TEST_DISABLE_NIX_FALLBACK", "") != "1" and
    nixAvailable()

proc fallbackItem(spec: M12FallbackSpec; projectRoot, filePath: string): TestItem =
  let
    info = providerInfo(spec)
    relative = normalizedRelative(projectRoot, filePath)
    selector = relative
  TestItem(
    id: makeTestItemId(info.id, info.language, info.framework, relative,
        selector),
    providerId: info.id,
    language: info.language,
    framework: info.framework,
    name: splitFile(filePath).name,
    kind: tikCase,
    file: relative,
    range: SourceRange(startLine: 1, startColumn: 1, endLine: 1,
        endColumn: 1),
    selector: selector,
    parentId: "",
    tags: @[spec.language, "m12-fallback", "file"],
    location: LocationProvenance(source: lskFallback,
        detail: spec.entryPointDetail,
        confidence: lcLow),
    stale: false,
    staleReason: "")

proc fallbackFileCatalog*(spec: M12FallbackSpec; projectRoot,
    filePath: string): ProviderResult[TestCatalog] =
  let info = providerInfo(spec)
  if not fileExists(filePath) or not spec.hasSupportedExtension(filePath):
    return ProviderResult[TestCatalog](
      diagnostics: @[diagnostic(dsWarning,
          "not a supported " & spec.language & " fixture source file",
          filePath)],
      value: TestCatalog(schemaVersion: TestCatalogSchemaVersion,
          provider: info, items: @[], diagnostics: @[]))
  ProviderResult[TestCatalog](
    diagnostics: @[],
    value: TestCatalog(schemaVersion: TestCatalogSchemaVersion,
      provider: info,
      items: @[fallbackItem(spec, projectRoot, filePath)],
      diagnostics: @[diagnostic(dsInfo, spec.limitations, filePath)]))

proc fallbackProjectCatalog*(spec: M12FallbackSpec;
    projectRoot: string): ProviderResult[TestCatalog] =
  let info = providerInfo(spec)
  var catalog = TestCatalog(schemaVersion: TestCatalogSchemaVersion,
      provider: info, items: @[], diagnostics: @[])
  for path in spec.sourceFiles(projectRoot):
    catalog.items.add fallbackItem(spec, projectRoot, path)
  catalog.diagnostics.add diagnostic(dsInfo, spec.limitations, projectRoot)
  ProviderResult[TestCatalog](diagnostics: @[], value: catalog)

proc commandWithNixShell(command, runTool: string;
    nixPackages: seq[string]): string =
  if toolAvailable(runTool):
    return command
  if nixPackages.len > 0 and m12NixAvailable():
    var args = @["nix", "shell"]
    for pkg in nixPackages:
      args.add "nixpkgs#" & pkg
    args.add @["-c", "/bin/sh", "-lc", command]
    return toolWord("nix") & " " & commandLine(args[1 .. ^1])
  command

proc runShellCommand*(spec: M12FallbackSpec; scope: TestScope;
    command: string): ProviderResult[seq[TestEvent]] {.gcsafe.} =
  {.cast(gcsafe).}:
    if command.len == 0:
      return ProviderResult[seq[TestEvent]](
        diagnostics: @[diagnostic(dsError, "empty fallback command", scope.file)],
        value: @[])
    if not toolAvailable(spec.runTool) and not m12NixAvailable():
      return ProviderResult[seq[TestEvent]](
        diagnostics: @[missingToolDiagnostic(spec.runTool, spec.nixPackages,
            scope.file)],
        value: @[])

    let
      finalCommand = commandWithNixShell(command, spec.runTool,
          spec.nixPackages)
      runId = spec.providerId & ":run:" & $scope.kind & ":" & scope.selector
      testId = if scope.testId.len > 0: scope.testId else: scope.selector
    var events = @[
      event(tekRunStarted, spec.providerId, runId, testId,
          message = finalCommand),
      event(tekTestStarted, spec.providerId, runId, testId,
          message = scope.selector)
    ]
    let started = epochTime()
    let outcome = execCapturedShell(finalCommand, cwd = scope.projectRoot)
    let duration = int((epochTime() - started) * 1000)
    if outcome.output.len > 0:
      events.add event(tekOutput, spec.providerId, runId, testId,
          output = outcome.output, durationMs = duration)
    # Shared with the M11 native and C/C++ providers so the failure branch
    # cannot drift from the passing one again; see
    # `native_m11_common.unitOutcomeEvents` for why `tekTestFinished` has to be
    # on both. The M12 fallback languages have no machine-readable reporter at
    # all, so this single event stands for the whole file the command ran.
    events.add unitOutcomeEvents(spec.providerId, runId, testId,
        outcome.exitCode,
        "fallback command exited with " & $outcome.exitCode, outcome.output,
        duration)
    if outcome.exitCode == 0:
      ProviderResult[seq[TestEvent]](diagnostics: @[], value: events)
    else:
      ProviderResult[seq[TestEvent]](
        diagnostics: @[diagnostic(dsError,
            "fallback execution failed with exit code " & $outcome.exitCode,
            scope.file)],
        value: events)

proc unsupportedSingle*(spec: M12FallbackSpec; scope: TestScope;
    action: string): ProviderResult[seq[TestEvent]] =
  ProviderResult[seq[TestEvent]](
    diagnostics: @[diagnostic(dsWarning,
        spec.displayName & " does not advertise " & action &
        " because M12 has no reliable framework-native single-test selector; " &
        "use file-level fixture actions",
        scope.file)],
    value: @[])

proc fallbackRunWithTools(spec: M12FallbackSpec; scope: TestScope): ProviderResult[
    seq[TestEvent]] {.gcsafe.} =
  if scope.kind == tskSingle:
    return unsupportedSingle(spec, scope, "single-test execution")
  let command =
    if scope.kind == tskProject:
      spec.projectCommand(scope.projectRoot)
    else:
      spec.fileCommand(scope.projectRoot, scope.file)
  runShellCommand(spec, scope, command)

proc fallbackRecordWithTools(spec: M12FallbackSpec; scope: TestScope): ProviderResult[
    seq[TestEvent]] {.gcsafe.} =
  if scope.kind == tskSingle:
    return unsupportedSingle(spec, scope, "single-test recording")
  if scope.kind != tskFile:
    return ProviderResult[seq[TestEvent]](
      diagnostics: @[diagnostic(dsWarning,
          spec.displayName & " M12 recording supports file-level fixtures only",
          scope.file)],
      value: @[])
  if not spec.canRecordFile:
    return ProviderResult[seq[TestEvent]](
      diagnostics: @[diagnostic(dsWarning,
          spec.displayName & " does not advertise file-level recording in M12; " &
          "run support remains available",
          scope.file)],
      value: @[])
  if not toolAvailable(spec.runTool) and not m12NixAvailable():
    return ProviderResult[seq[TestEvent]](
      diagnostics: @[missingToolDiagnostic(spec.runTool, spec.nixPackages,
          scope.file)],
      value: @[])
  {.cast(gcsafe).}:
    case spec.providerId
    of "pascal-fallback":
      let
        exe = tempExecutable("ct-m12-pascal", scope.file)
        buildDir = exe & "-build"
        buildCommand = commandWithNixShell(
          toolWord("mkdir") & " -p " & shellQuote(buildDir) & " && " &
            nixToolWord("fpc") & " -g -FU" &
            shellQuote(buildDir) & " -o" & shellQuote(exe) & " " &
            shellQuote(scope.file),
          spec.runTool, spec.nixPackages)
        build = execCapturedShell(buildCommand, cwd = scope.projectRoot)
      if build.exitCode != 0:
        return ProviderResult[seq[TestEvent]](
          diagnostics: @[diagnostic(dsError,
              "Pascal fixture build failed with exit code " & $build.exitCode,
              scope.file)],
          value: @[event(tekFailure, spec.providerId,
              spec.providerId & ":record-build:" & scope.selector,
              if scope.testId.len > 0: scope.testId else: scope.selector,
              some(tsFailed), "Pascal fixture build failed", build.output)])
      return recordCommand(spec.providerId, scope, @[exe], @[],
          normalizedRelative(scope.projectRoot, scope.file))
    of "fortran-fallback":
      let
        exe = tempExecutable("ct-m12-fortran", scope.file)
        buildCommand = commandWithNixShell(
          nixToolWord("gfortran") & " -g -O0 -o " & shellQuote(exe) & " " &
            shellQuote(scope.file),
          spec.runTool, spec.nixPackages)
        build = execCapturedShell(buildCommand, cwd = scope.projectRoot)
      if build.exitCode != 0:
        return ProviderResult[seq[TestEvent]](
          diagnostics: @[diagnostic(dsError,
              "Fortran fixture build failed with exit code " & $build.exitCode,
              scope.file)],
          value: @[event(tekFailure, spec.providerId,
              spec.providerId & ":record-build:" & scope.selector,
              if scope.testId.len > 0: scope.testId else: scope.selector,
              some(tsFailed), "Fortran fixture build failed", build.output)])
      return recordCommand(spec.providerId, scope, @[exe], @[],
          normalizedRelative(scope.projectRoot, scope.file))
    of "assembly-fallback":
      let
        exe = tempExecutable("ct-m12-asm", scope.file)
        buildCommand = commandWithNixShell(
          nixToolWord("gcc") & " -g -no-pie -x assembler-with-cpp -o " & shellQuote(exe) &
            " " & shellQuote(scope.file),
          spec.runTool, spec.nixPackages)
        build = execCapturedShell(buildCommand, cwd = scope.projectRoot)
      if build.exitCode != 0:
        return ProviderResult[seq[TestEvent]](
          diagnostics: @[diagnostic(dsError,
              "Assembly fixture build failed with exit code " & $build.exitCode,
              scope.file)],
          value: @[event(tekFailure, spec.providerId,
              spec.providerId & ":record-build:" & scope.selector,
              if scope.testId.len > 0: scope.testId else: scope.selector,
              some(tsFailed), "Assembly fixture build failed", build.output)])
      return recordCommand(spec.providerId, scope, @[exe], @[],
          normalizedRelative(scope.projectRoot, scope.file))
    of "ada-fallback":
      # Ada builds before it records, like Pascal/Fortran/assembly above, and
      # for the same reason plus one that is specific to it.
      #
      # THE GENERAL REASON. `recordFallback`'s tail records
      # `sh -lc '<fileCommand>'`, so everything the fixture command runs is
      # recorded, not just the fixture. `adaFileCommand` is the only M12
      # command that shells out to `rm`, `mkdir` and `cp` — Fortran compiles
      # and runs, Pascal makes its unit directory in its BUILD command (which
      # runs here, outside the recording), and assembly assembles. Ada was
      # never added to this dispatch, so it alone took the tail and recorded
      # its own scratch-directory setup.
      #
      # WHY THAT IS NOT MERELY UNTIDY. Those three utilities are resolved by
      # the recorded login shell, so they are the platform's, while
      # `libct_interpose.so` is built from the recorder sibling against the
      # dev shell's C library. Preloading the second into the first is a
      # cross-libc load, and on the CI image it fails outright at the first
      # link of the chain:
      #
      #   rm: /lib/x86_64-linux-gnu/libc.so.6: version `GLIBC_2.38' not found
      #       (required by .../codetracer-native-recorder/ct_cli/libct_interpose.so)
      #
      # `&&` then short-circuits, `sh` exits 1, and the provider reports
      # "native recording failed with exit code 1" with no trace — which reads
      # as a recorder fault but is the fixture recording the wrong processes.
      # gnatmake's own output is built by the dev shell's toolchain, so once
      # only that executable is recorded the preload is same-libc again.
      #
      # WHY THE SCRATCH DIRECTORY IS STILL NEEDED. gnatmake writes .ali and .o
      # beside the source it compiles, so the fixture tree must not be the
      # build directory. That is a setup concern, and setup belongs here,
      # where a non-zero exit is reported as a build failure, rather than
      # inside the recording.
      let
        exe = tempExecutable("ct-m12-ada", scope.file)
        buildDir = exe & "-build"
        parsed = splitFile(scope.file)
        buildFile = buildDir / (parsed.name & parsed.ext)
        buildCommand = commandWithNixShell(
          toolWord("rm") & " -rf " & shellQuote(buildDir) & " && " &
            toolWord("mkdir") & " -p " &
            shellQuote(buildDir) & " && " & toolWord("cp") & " " & shellQuote(scope.file) & " " &
            shellQuote(buildFile) & " && cd " & shellQuote(buildDir) &
            " && " & nixToolWord("gnatmake") & " -g -o " & shellQuote(exe) & " " &
            shellQuote(buildFile),
          spec.runTool, spec.nixPackages)
        build = execCapturedShell(buildCommand, cwd = scope.projectRoot)
      if build.exitCode != 0:
        return ProviderResult[seq[TestEvent]](
          diagnostics: @[diagnostic(dsError,
              "Ada fixture build failed with exit code " & $build.exitCode,
              scope.file)],
          value: @[event(tekFailure, spec.providerId,
              spec.providerId & ":record-build:" & scope.selector,
              if scope.testId.len > 0: scope.testId else: scope.selector,
              some(tsFailed), "Ada fixture build failed", build.output)])
      return recordCommand(spec.providerId, scope, @[exe], @[],
          normalizedRelative(scope.projectRoot, scope.file))
    of "lean-fallback":
      return recordCommand(spec.providerId, scope, @["lean", "--run",
          scope.file], spec.nixPackages,
          normalizedRelative(scope.projectRoot, scope.file))
    else:
      discard
  let command = spec.fileCommand(scope.projectRoot, scope.file)
  recordCommand(spec.providerId, scope, @["/bin/sh", "-lc", commandWithNixShell(
      command, spec.runTool, spec.nixPackages)], @[],
      normalizedRelative(scope.projectRoot, scope.file))

template withTools(call, file: untyped): untyped =
  ## A tool that the command needs and that is not there is said, not searched
  ## for by a shell.
  try: call
  except OSError as missing:
    ProviderResult[seq[TestEvent]](
      diagnostics: @[diagnostic(dsError, missing.msg, file)], value: @[])

proc fallbackRun*(spec: M12FallbackSpec; scope: TestScope): ProviderResult[
    seq[TestEvent]] {.gcsafe.} =
  withTools(fallbackRunWithTools(spec, scope), scope.file)

proc fallbackRecord*(spec: M12FallbackSpec; scope: TestScope): ProviderResult[
    seq[TestEvent]] {.gcsafe.} =
  withTools(fallbackRecordWithTools(spec, scope), scope.file)

proc newM12FallbackProvider*(spec: M12FallbackSpec): M1Provider =
  var provider = TestProvider(info: providerInfo(spec))
  provider.detect = proc(projectRoot: string): ProviderResult[bool] {.gcsafe.} =
    {.cast(gcsafe).}:
      ProviderResult[bool](diagnostics: @[],
          value: spec.hasSourceProject(projectRoot))
  provider.discoverFile = proc(projectRoot, file: string): ProviderResult[
      TestCatalog] {.gcsafe.} =
    fallbackFileCatalog(spec, projectRoot, file)
  provider.discoverProject = proc(projectRoot: string): ProviderResult[
      TestCatalog] {.gcsafe.} =
    fallbackProjectCatalog(spec, projectRoot)
  provider.locateTests = proc(projectRoot, file: string): ProviderResult[seq[
      TestItem]] {.gcsafe.} =
    let catalog = fallbackFileCatalog(spec, projectRoot, file)
    ProviderResult[seq[TestItem]](diagnostics: catalog.value.diagnostics,
        value: catalog.value.items)
  provider.run = proc(scope: TestScope): ProviderResult[seq[
      TestEvent]] {.gcsafe.} =
    fallbackRun(spec, scope)
  provider.record = proc(scope: TestScope): ProviderResult[seq[
      TestEvent]] {.gcsafe.} =
    fallbackRecord(spec, scope)
  provider.parseEvent = proc(raw: string): ProviderResult[
      TestEvent] {.gcsafe.} =
    parseProviderEventLine(spec.providerId, raw)
  provider.mapTraceEntryPoints = proc(catalog: TestCatalog; traces: seq[
      TraceMetadata]): ProviderResult[Table[string, TraceMetadata]] {.gcsafe.} =
    mapTraceByCatalogId(catalog, traces)
  M1Provider(provider: provider, relevantConfigFiles: spec.projectMarkers)
