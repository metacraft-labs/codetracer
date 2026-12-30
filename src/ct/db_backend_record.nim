import ../common/tool_lookup
import std/[ options, os, osproc, strutils, strformat, sequtils, json ],
  json_serialization,
  uuid4,
  ../common/[ lang, paths, types, trace_index ],
  utilities/[ env, language_detection, zip ],
  cli/[ logging, help ],
  globals,
  trace/storage_and_import,
  trace/ctfs_sources,
  trace/recorder_dispatch,
  trace/recorder_output, trace/recorder_output_files,
  trace/trace_container,
  trace/nim_sources,
  trace/python_recorder,
  trace/recorder_version_probe,
  trace/record_assessment,
  trace/shell
from ../common/config import loadConfig

var recordedTargetExitCode = 0
  ## Non-zero exit code of the recorded program when its recorder still left a
  ## recording of it. Propagated only AFTER `importTrace` and `recordingId:`
  ## emission so failing programs stay replayable.

var heldBefore: RecordingFiles
  ## What the recording's folder held of recordings before the recorder ran.

proc requireRecordingOfThisRun(traceFolder: string) =
  ## Stop with a message unless the recording in `traceFolder` is what this
  ## run wrote. Every route comes here just before its import: a recorder can
  ## exit with 0 and have written nothing, or write under another name.
  let earlier = fileFromBefore(heldBefore, traceFolder)
  if earlier.len > 0:
    errorMessage "error: this recording is not stored: the recorder left " &
      earlier & " as it was before the run"
    errorMessage "help: name a folder that holds no other recording; anything this run wrote is in " &
      traceFolder
    quit(1)

proc recordableInPackage(): seq[string] =
  recordableHere(resolvePythonRecorder().command,
    loadConfig(folder = getCurrentDir(), inTest = false).rrBackend.enabled)

proc missingRecorderLines(sel: RecorderSelector;
                          missing: seq[RecorderArtifact]): seq[string] =
  for artifact in missing:
    # The user named one: what else could be recorded, named or installed would
    # only hide that it is not usable.
    let refused = refusedLines(artifact.envVar,
                               "this " & displayName(sel) & " program is")
    if refused.len > 0: return refused
  if developmentCheckout(): missingRecorderMessage(sel, missing)
  else:
    missingRecorderMessage(sel, missing, inPackage = true,
      recordable = recordableInPackage())

proc sayMissingRecorder(sel: RecorderSelector; missing: seq[RecorderArtifact]) =
  for line in missingRecorderLines(sel, missing):
    errorMessage line
  quit(1)

template importRecorderOutput(traceFolder: string,
                              recorderName: string, recorder: RecorderArtifact,
                              sibling: string, installHint: seq[string],
                              importCall: untyped): untyped =
  ## ``importCall`` imports what the recorder ``recorder`` has just written
  ## into ``traceFolder`` (``requireRecordingOfThisRun``).
  ##
  ## A refusal on the trace's format VERSION is not the trace's fault but a
  ## mismatch between that recorder and this `ct` (GitHub #909): report it
  ## as such, with both versions and the side that is behind, and exit 1
  ## before anything is registered -- the refusal is raised by
  ## ``readCtfsMetaDat`` / ``openCtfs`` before ``importTrace`` copies or
  ## records anything.
  ##
  ## Each argument is evaluated once, and only on the refusal path:
  ## ``recorder`` may be a call (``recorderArtifactOf``, which resolves the
  ## toolchain).  A ``loaded`` recorder (PHP's ``codetracer.so``) is never
  ## run: it is not a program.  The ``--version`` probe is bounded
  ## (``recorder_version_probe``), so it cannot hold the refusal up.
  requireRecordingOfThisRun(traceFolder)
  try:
    importCall
  except TraceFormatVersionRefused as refusal:
    let artifact = recorder
    let reported =
      if artifact.loaded: ""
      else: recorderVersionLine(artifact.path, args = artifact.args)
    for line in staleRecorderMessage(recorderName, artifact, reported,
                                     refusal.part, refusal.found,
                                     refusal.readable,
                                     (if developmentCheckout(): sibling else: ""),
                                     installHint):
      errorMessage line
    quit(1)

proc keepRecordingOfFailedProgram(traceFolder: string; exitCode: int;
                                  failure: string; withSteps = true) =
  ## A recorder exited with ``exitCode``, not 0. It passes the program's status
  ## on, so that alone does not say whether the program or the recorder
  ## failed. What this run wrote decides: with a recording that can be read
  ## (``unusableContainer``) the import goes on, and `ct` exits with
  ## ``exitCode`` after it. Otherwise ``failure`` is said with the reason, and
  ## nothing is imported. A format version that cannot be read is such a reason
  ## here: after a failure it says as little about the recorder's age as any
  ## other damage.
  ##
  ## A recorder that crashes after it has written steps cannot be told from a
  ## program that failed.
  let shape = detectTraceFolderShape(traceFolder, allowSession = false)
  let earlier = fileFromBefore(heldBefore, traceFolder)
  let problem =
    if shape.kind == TraceShapeMissing: describeMissingTraceContainer(traceFolder)
    elif earlier.len > 0: earlier & " was there before this run"
    elif shape.kind == TraceShapeCtfs: unusableContainer(shape.path, withSteps)
    else: shape.path & " is not a container, and whether it is whole cannot be checked"
  if problem.len > 0:
    echo failure
    echo "error: no recording is stored: " & problem
    quit(1)
  recordedTargetExitCode = exitCode

proc failedProgramNote(exitCode: int; recordingId: string): string =
  ## What `ct record` says when the recorded program failed. It does not say
  ## that the recording reaches the program's end: nothing reports that yet.
  let signal = if exitCode in 129 .. 192:
      " (what a program ended by signal " & $(exitCode - 128) & " gives)"
    else: ""
  "note: the program ended with status " & $exitCode & signal &
    ". Its recording is kept: " & recordingId

proc recorderArtifactOf(sel: RecorderSelector, exe: string,
                        pythonRecorder = RecorderCommand()): RecorderArtifact =
  ## The recorder half of ``sel``'s toolchain (label, override, resolved
  ## path), or -- for a selector the table has none for -- ``exe`` itself.
  for artifact in recorderRequirements(sel, pythonRecorder):
    if artifact.kind == raRecorder and artifact.path.len > 0:
      return artifact
  RecorderArtifact(kind: raRecorder, label: exe.extractFilename, path: exe)

proc recordSymbols(sourceDir: string, outputFolder: string, lang: Lang) =
  var ctagsArgs = @[
    "--exclude=.git",
    "-R", # Recurse subdirectories
    "--output-format=json",
    "--fields=NFnK", # Get name, file, line and kind,
    "--kinds-all=*" # Get all possible tags
  ]

  if lang == LangNoir:
    # TODO: for now we will use Rust parser (there isn't one for Noir)
    ctagsArgs.add("--langmap=Rust:.nr")
    ctagsArgs.add("--languages=Rust")

  try:
    var correctSourceDir = sourceDir
    if sourceDir.endsWith(".nr") and fileExists(sourceDir):
      while not fileExists(correctSourceDir / "Nargo.toml"):
        if correctSourceDir == "":
          raise newException(CatchableError, "Can't find \"Nargo.toml\"")

        correctSourceDir = parentDir(correctSourceDir)

    ctagsArgs.add(correctSourceDir)

    let data = execProcess(resolvedTool(ctagsExe()), workingDir=correctSourceDir, args=ctagsArgs, options={})
    var symbols: seq[Symbol] = @[]

    for line in data.split('\n'):
      if line.len != 0:
        symbols.add(line.parseJson.to(Symbol))

    if not dirExists outputFolder:
      createDir outputFolder

    writeFile(outputFolder / "symbols.json", $(%* symbols))

  except:
    echo getCurrentExceptionMsg()
    echo ""
    echo "WARNING: Can't extract symbols. Some functionality may not work correctly!"
    echo ""

const ProgramExitCodeFile = "program-exit-code"
  ## Where `ct-native-replay record` says what the program it recorded exited
  ## with: a file with that number, in the recording's folder. Its own exit
  ## status says whether there is a recording, so it cannot say this too. A
  ## `ct-native-replay` that does not write the file reports nothing.

proc takeProgramExitCode(traceFolder: string): int =
  ## The number in `ProgramExitCodeFile`, or 0 without one. The file is not
  ## part of the recording and is removed.
  let path = traceFolder / ProgramExitCodeFile
  if not fileExists(path):
    return 0
  try:
    result = readFile(path).strip.parseInt
  except ValueError, IOError:
    echo "warning: could not read the recorded program's exit code: " &
      getCurrentExceptionMsg()
  removeFile(path)

proc recordWithCtRrSupport(
    ctRRSupportExe: string,
    program: string, args: seq[string],
    traceFolder: string,
    # M-REC-3: UUIDv7 recording-id string; empty == NO_RECORDING_ID.
    recordingId: string,
    traceKind: string,
    nativeBackend: string = ""): Trace =

  createDir(traceFolder)
  let outputArg =
    if nativeBackend == "mcr":
      traceFolder / "trace"
    else:
      traceFolder
  var recordArgs = @["record"]
  if nativeBackend.len > 0:
    recordArgs = recordArgs.concat(@["--backend", nativeBackend])
  recordArgs = recordArgs.concat(@["-o", outputArg, program]).concat(args)
  # The folder can be one the user named; what an earlier run left is not read.
  removeFile(traceFolder / ProgramExitCodeFile)
  let process = startProcess(
    ctRRSupportExe,
    args = recordArgs,
    options = {poEchoCmd, poParentStreams}
  )
  let code = waitForExit(process)
  if code != 0:
    echo fmt"error: ct-native-replay returned exit code ", code
    quit(exitCodeToQuitWith(code))
  recordedTargetExitCode = takeProgramExitCode(traceFolder)
  # A Nim program's own sources: the DWARF names only the generated C
  # (`trace/nim_sources`). The program may be the `.nim` file or the binary
  # built from it; the generated C kept in the recording's `nimcache/` is
  # what says it is a Nim program.
  if dirExists(traceFolder / "nimcache"):
    addToTracePaths(traceFolder, bundleNimSources(traceFolder))

  # import replay trace metadata written by ct-native-replay.
  result = importRecorderOutput(traceFolder, "native",
      RecorderArtifact(kind: raRecorder, label: "ct-native-replay",
                       path: ctRRSupportExe),
      "", @[]):
    importTrace(traceFolder, recordingId, NO_PID, LangUnknown, DB_SELF_CONTAINED_DEFAULT, traceKind=traceKind,
                ownRecording = true)


proc copyMacroSourcemaps(nimcacheDir, traceFolder: string) =
  ## Copy the compiler's ``macro_sourcemap*.json`` from ``nimcacheDir`` to the
  ## trace folder root.
  ##
  ## The codetracer Nim fork writes the macro-expansion map into the nimcache
  ## (codetracer-nim ``compiler/cgen.nim`` ``cgenWriteModules``: "a build side
  ## output … written into the nimcache"), but every reader looks for it in
  ## the trace folder ROOT: replay-server's ``load_macro_sourcemaps``
  ## (``src/db-backend/src/macro_sourcemap.rs``, called with the launch's
  ## trace folder), the native backend's twin of it, and the GUI's
  ## ``findMacroSourcemapPath`` (``src/frontend/index/traces.nim``), whose
  ## answer decides ``hasMacroSourcemap``.  All three document it as "placed
  ## in the trace directory during recording"; this is that placement.
  ##
  ## Best effort, like the native backend's ``copy_sourcemap_files``: the
  ## recording is complete without it (only macro-expansion views lose their
  ## data), so a failure is reported and the recording goes on.
  if not dirExists(nimcacheDir):
    return
  for kind, path in walkDir(nimcacheDir):
    if kind notin {pcFile, pcLinkToFile}:
      continue
    let name = path.extractFilename
    if name.startsWith("macro_sourcemap") and name.endsWith(".json"):
      try:
        copyFile(path, traceFolder / name)
      except OSError:
        echo fmt"warning: could not copy {path} to {traceFolder}: " &
          getCurrentExceptionMsg()

proc recordNim(
    program: string, args: seq[string],
    traceFolder: string,
    # M-REC-3: UUIDv7 recording-id string; empty == NO_RECORDING_ID.
    recordingId: string): Trace =
  ## Record a Nim program.
  ##
  ## Two flows, dispatched on the source extension:
  ##
  ## * ``.nims`` — evaluated with ``nim e --trace:<traceFolder>/trace.ct
  ##   <program>``.  The M-nim tracer (codetracer-nim,
  ##   ``feature/M-nim-column-aware``) emits a CTFS-format ``.ct`` container
  ##   straight into the trace folder, which importTrace then ingests.
  ##
  ## * ``.nim`` (default) — first compiled to a native binary in the trace
  ##   folder with debug info, no optimisation and the generated C kept in
  ##   ``<traceFolder>/nimcache`` (``nimNativeCompileArgs`` in
  ##   ``trace/recorder_dispatch.nim``, the counterpart of the native backend's
  ##   ``compile_nim``), then recorded with the MCR ``ct-mcr record`` tool.
  ##   MCR writes a ``trace.ct`` container next to the binary, again
  ##   consumable by importTrace.  The replay needs that DWARF to place even
  ##   its entry stop: a ``-d:release`` build without it recorded fine and
  ##   then failed every launch with "MCR run-to-entry stopped without source
  ##   location".  The compiler's ``macro_sourcemap_*.json`` is copied from
  ##   the nimcache to the trace folder root, where its readers look
  ##   (``copyMacroSourcemaps``).
  ##
  ## The temp compile step is the simplest plausible bridge — it intentionally
  ## does not handle multi-file Nim projects with ``.nimble`` manifests or
  ## custom ``config.nims``.  Those should land as follow-ups once the basic
  ## ``ct record example.nim`` flow is wired through.
  createDir(traceFolder)
  let ext = program.splitFile.ext.toLowerAscii

  if nimCompilerExe().len == 0:
    echo "error: Nim compiler not found. Set CODETRACER_NIM_EXE_PATH or ensure `nim` is on PATH."
    quit(1)

  if ext == ".nims":
    # ``nim e`` invokes the script VM (the same path the M-nim tracer
    # instruments).  ``--trace:<path>`` is gated by the optTraceVM global
    # option in the codetracer-nim fork; the resulting ``.ct`` container
    # ends up at ``<traceFolder>/trace.ct``.
    let traceOut = traceFolder / "trace.ct"
    var nimArgs = @[
      "e",
      "--trace:" & traceOut,
      program
    ]
    nimArgs = nimArgs.concat(args)
    let process = startProcess(
      nimCompilerExe(),
      args = nimArgs,
      options = {poParentStreams})
    let recordPid = process.processId
    let exitCode = waitForExit(process)
    if exitCode != 0:
      keepRecordingOfFailedProgram(traceFolder, exitCode,
        fmt"error: nim e tracer exited with {exitCode} for {program}")
    return importRecorderOutput(traceFolder, "Nim",
        RecorderArtifact(kind: raRecorder, label: "nim",
                         envVar: "CODETRACER_NIM_EXE_PATH",
                         path: nimCompilerExe()),
        "", @[]):
      importTrace(traceFolder, recordingId, recordPid, LangNim,
          DB_SELF_CONTAINED_DEFAULT, traceKind="db", ownRecording = true)

  # Default (``.nim`` and any other Nim-recognised extension we may add
  # later): compile to a native binary then hand off to MCR.
  if mcrRecorderExe().len == 0:
    let sel = selector(slNim, tiNative, raMcr)
    sayMissingRecorder(sel, missingArtifacts(sel))

  let compiledName = program.splitFile.name
  let binaryPath = traceFolder / compiledName
  let nimcacheDir = traceFolder / "nimcache"
  let compileProcess = startProcess(
    nimCompilerExe(),
    args = nimNativeCompileArgs(program, binaryPath, nimcacheDir),
    options = {poEchoCmd, poParentStreams})
  let compileExit = waitForExit(compileProcess)
  if compileExit != 0:
    echo fmt"error: nim c exited with {compileExit} for {program}"
    quit(1)
  copyMacroSourcemaps(nimcacheDir, traceFolder)
  # The Nim sources the generated C was made from, which the DWARF does not
  # name (`trace/nim_sources`). Record them in `paths.json` as well so local
  # MCR recordings never fall back to a root-stripped `files/` walk.
  addToTracePaths(traceFolder, bundleNimSources(traceFolder))

  # MCR ``record -o <out.ct>`` produces a single CTFS container.  We point it
  # at ``<traceFolder>/trace.ct`` so importTrace's findCtFileInFolder picks
  # it up by the canonical name.
  let traceOut = traceFolder / "trace.ct"
  var recordArgs = @[
    "record",
    "-o", traceOut,
    "--",
    binaryPath
  ]
  recordArgs = recordArgs.concat(args)
  let process = startProcess(
    mcrRecorderExe(),
    args = recordArgs,
    options = {poEchoCmd, poParentStreams})
  let recordPid = process.processId
  let exitCode = waitForExit(process)
  if exitCode != 0:
    keepRecordingOfFailedProgram(traceFolder, exitCode,
      fmt"error: ct-mcr record exited with {exitCode} for {binaryPath}",
      withSteps = false)
  result = importRecorderOutput(traceFolder, "Nim",
      RecorderArtifact(kind: raRecorder, label: "ct-mcr",
                       envVar: "CODETRACER_CT_MCR_CMD",
                       path: mcrRecorderExe()),
      "codetracer-native-recorder",
      @["build it with `cd ../codetracer-native-recorder && just build-ct-mcr`"]):
    importTrace(traceFolder, recordingId, recordPid, LangNim,
        DB_SELF_CONTAINED_DEFAULT, traceKind="db", ownRecording = true)


# rr patches for ruby/other vm-s: not supported now, instead
# in db backend support only direct traces

proc recordNativeServer(
    program: string, args: seq[string], traceFolder: string,
    recordingId: string): Trace =
  ## ``ct record --server`` for the native family.
  ##
  ## A native server has no middleware seam — nginx does not know what a
  ## CodeTracer request span is — so codetracer-native-recorder ships a
  ## separate supervisor, ``ct_server_record`` (installed as
  ## ``codetracer-native-recorder``), which drives ``ct-mcr`` for the
  ## long-running process, time-slices the result and then DISCOVERS the
  ## request spans from the recording's own syscall payloads.  That is the
  ## flow `just demo-request-panel native` runs by hand; this is the same
  ## flow behind the flag.
  if nativeServerRecorderExe().len == 0 and not developmentCheckout():
    errorMessage "error: this package can't record native servers yet."
    quit(1)
  if nativeServerRecorderExe().len == 0:
    errorMessage "error: the native server recorder `codetracer-native-recorder` " &
      "was not found, so `ct record --server` cannot record this program."
    errorMessage "help: set CODETRACER_NATIVE_SERVER_RECORDER_PATH=/path/to/it, or"
    errorMessage "help:   build it with `cd ../codetracer-native-recorder && just build`;"
    errorMessage "help:   it produces ct_server_record/codetracer-native-recorder."
    quit(1)

  createDir(traceFolder)
  # This recorder adds the requests it finds to every container in its folder,
  # so afterwards nothing says which one this run made.
  let earlier = recordingAmong(heldBefore)
  if earlier.len > 0:
    errorMessage "error: `ct record --server` needs a folder that holds no " &
      "recording, and there is " & earlier
    errorMessage "help: name another folder with `-o`"
    quit(1)
  # Any native language; the guidance text is the same for all of them and
  # `selectorOfLang(LangC)` is the native family's representative.
  for line in serverGuidance(selectorOfLang(LangC), traceFolder):
    echo "codetracer: " & line
  flushFile(stdout)

  let process = startProcess(
    nativeServerRecorderExe(),
    args = @["--out-dir", traceFolder, "--", program].concat(args),
    workingDir = getCurrentDir(),
    options = {poParentStreams})
  let recordPid = process.processId
  let exitCode = waitForExit(process)
  # 130/143 are the shell conventions for SIGINT / SIGTERM, which is how a
  # server recording is normally stopped.
  if exitCode notin [0, 130, 143]:
    keepRecordingOfFailedProgram(traceFolder, exitCode,
      fmt"error: the native server recorder exited with {exitCode}",
      withSteps = false)

  importRecorderOutput(traceFolder, "native server",
      RecorderArtifact(kind: raRecorder, label: "codetracer-native-recorder",
                       envVar: "CODETRACER_NATIVE_SERVER_RECORDER_PATH",
                       path: nativeServerRecorderExe()),
      "codetracer-native-recorder",
      @["build it with `cd ../codetracer-native-recorder && just build`"]):
    importTrace(traceFolder, recordingId, recordPid, LangUnknown,
                DB_SELF_CONTAINED_DEFAULT, traceKind = "rr", ownRecording = true)

proc requireRecorder(sel: RecorderSelector,
                     pythonRecorder = RecorderCommand()) =
  ## Fail with a precise, actionable message when a target's recording
  ## toolchain is not installed — never fall through to a different backend
  ## and never spawn the empty string.
  ##
  ## Takes the SELECTOR, not a `Lang`: a `.nims` (`tiNimVm`) needs only the
  ## Nim compiler, a `.nim` (`tiNative` / `raMcr`) needs it AND `ct-mcr`.  With
  ## one `LangNim` arm this demanded `ct-mcr` for both.
  ##
  ## Before this check the recorder path was resolved out of ``paths.nim``
  ## and passed straight to ``startProcess``.  When the lookup failed the exe
  ## was ``""``, ``startProcess`` raised, ``record``'s ``except
  ## CatchableError`` swallowed it, and ``ct`` registered a trace for a
  ## recording that never ran.  The remedies come from the per-language table
  ## in ``trace/recorder_dispatch.nim``; Python's come from
  ## ``trace/python_recorder.nim`` (``requirePythonRecorder``).
  let missing = missingArtifacts(sel, pythonRecorder)
  let tool = recorderToolFor(sel)
  if tool.supported and missing.len == 0:
    return
  sayMissingRecorder(sel, missing)

proc requirePythonRecorder(pythonInterpreter: string): RecorderCommand =
  ## The command that records a Python program, or a message and exit 1.  The
  ## same resolution `ct record` has already done when it started this process;
  ## `db-backend-record` can also be run directly.
  let recorder = resolvePythonRecorder(pythonInterpreter)
  if not recorder.found:
    for line in recorder.errorLines:
      errorMessage line
    quit(1)
  if recorder.note.len > 0:
    errorMessage recorder.note
  recorder.command

proc recordDb(
    sel: RecorderSelector,
    lang: Lang,
    program: string, args: seq[string],
    backend: string, traceFolder: string, stylusTrace: string,
    # M-REC-3: UUIDv7 recording-id string; empty == NO_RECORDING_ID.
    recordingId: string, pythonInterpreter: string = "",
    pythonActivationPath: string = "",
    pythonTestFramework: string = "", pythonTestArgs: seq[string] = @[],
    server: bool = false, noirTestName: string = ""): Trace =
  ## `sel` selects the recorder; `lang` is the summary the recording is
  ## registered under (`Trace.lang`, a per-file fact summarised per recording
  ## — see `src/common/common_types/debugger_features/trace.nim`).
  ##
  ## Since LRS-5's second deletion round `sel` ALSO decides what the
  ## `recordings.lang` cell says, and it is the right thing to decide it: it
  ## is the assessment's answer, so a wasm crate registers as
  ## `rs-wasm-unknown-vm` and a `.nims` as what its ISA says, where the `Lang`
  ## summary alone could say neither.  The toolchain axis stays `tcUnknown`
  ## here — `sel` does not carry it (no recorder is selected by a toolchain),
  ## and writing a guessed one is exactly what design Q1 forbids.

  let pythonRecorder =
    if sel.language == slPython and sel.approach == raInstrumentedRuntime:
      requirePythonRecorder(pythonInterpreter)
    else:
      RecorderCommand()
  requireRecorder(sel, pythonRecorder)
  if sel.targetIsa == tiAcir and backend.len > 0 and backend != "plonky2":
    echo fmt"error: unsupported backend: {backend}"
    quit(1)

  createDir(traceFolder)
  # Materialized traces are CTFS-only; the recorders write a single
  # `<program>.ct` container into ``traceFolder`` directly, so we no longer
  # need to set CODETRACER_DB_TRACE_PATH (which used to point recorders at
  # a legacy event-stream sidecar).

  # The whole per-language argv/env table lives in trace/recorder_dispatch.nim
  # so it can be asserted by a test without recording anything.  See that
  # module's header for why it is not inlined here any more.
  let invocation = recorderInvocation(
    sel, program, traceFolder,
    RecorderOptions(
      backend: backend,
      stylusTrace: stylusTrace,
      pythonRecorder: pythonRecorder,
      pythonActivationPath: pythonActivationPath,
      pythonTestFramework: pythonTestFramework,
      pythonTestArgs: pythonTestArgs,
      server: server,
      noirTestName: noirTestName))

  if invocation.exe.len == 0:
    # Unreachable via ``requireRecorder`` above; kept as a hard stop so a
    # future selector added to the table but given no invocation fails loudly
    # instead of spawning "".
    errorMessage fmt"error: no recorder invocation is defined for {displayName(sel)}."
    errorMessage "help: add it to src/ct/trace/recorder_dispatch.nim."
    quit(1)

  if server:
    for line in serverGuidance(sel, traceFolder):
      echo "codetracer: " & line
    flushFile(stdout)

  for (name, value) in invocation.env:
    putEnv(name, value)

  let workdir = if invocation.workdir.len > 0: invocation.workdir
                else: getCurrentDir()

  let process = startProcess(
    invocation.exe,
    args = invocation.args.concat(args),
    workingDir = workdir,
    options = {poParentStreams}) # add poEchoCmd if you want to debug and see how the cmd might look
  let recordPid = process.processId
  let exitCode = waitForExit(process)
  if exitCode != 0:
    # A recorded SERVER is normally stopped with Ctrl-C or SIGTERM, so the
    # shell-convention exit codes for those (128 + SIGINT / 128 + SIGTERM)
    # are how a successful `ct record --server` ends.  Treating them as
    # failures would make the flag unusable.
    const SignalStopCodes = [130, 143]
    if not (server and exitCode in SignalStopCodes):
      # ct-mcr's recording holds threads, not the steps of a language recorder.
      keepRecordingOfFailedProgram(traceFolder, exitCode,
        fmt"error: recorder exited with {exitCode} for {lang}",
        withSteps = sel.approach != raMcr)

  let tool = recorderToolFor(sel)
  result = importRecorderOutput(traceFolder, displayName(sel),
                                recorderArtifactOf(sel, invocation.exe,
                                                   pythonRecorder),
                                tool.sibling, tool.installHint):
    importTrace(
      traceFolder, recordingId, recordPid, lang, DB_SELF_CONTAINED_DEFAULT,
      traceKind = "db",
      axesArg = some(TargetAxes(language: sel.language, targetIsa: sel.targetIsa,
                                toolchain: tcUnknown, approach: sel.approach)),
      ownRecording = true)


# record a program run
proc record(
    cmd: string, args: seq[string], compileCommand: string,
    langArg: Lang, isaOverrideArg: TargetIsa, backend: string, stylusTrace: string,
    test = false, basic = false,
    # M-REC-2: ``traceIDRecord`` is now a UUIDv7 recording-id string;
    # empty (``""`` == NO_RECORDING_ID) means "mint a fresh one".
    traceIDRecord: string = NO_RECORDING_ID, customPath: string = "", outputFolderArg: string = "",
    traceKind: string = "db", rrSupportPath: string = "",
    pythonInterpreter: string = "", pythonActivationPath: string = "", pythonWithDiff: bool = false,
    pythonTestFramework: string = "", pythonTestArgs: seq[string] = @[],
    server: bool = false, noirTestName: string = "",
    recognizedLang: Option[Lang] = none(Lang)): Trace =
  var traceID: string
  if traceIDRecord == NO_RECORDING_ID:
    traceID = trace_index.newID(test)
  else:
    traceID = traceIDRecord

  # if we are using the ct_wrapper.nim as in the tup dev build,
  # we need to use its pid as a record pid(which it puts in this env var),
  # because that's what index.nim sees
  # as the pid of the called process
  # otherwise this should be the directly called process, so we use `getCurrentProcessId`
  let recordPid = getEnv("CODETRACER_WRAPPER_PID", $(getCurrentProcessId())).parseInt
  trace_index.registerRecordingForPid(recordPid, traceID, test)

  let codetracerDir = if not test: codetracerShareFolder
                      elif customPath.len > 0: customPath
                      else: &"{codetracerTestDir}/records/"
  # M-REC-7: folder name is the bare ``recording_id`` (UUIDv7) — see paths.recordingFolder.
  let outputFolder = if outputFolderArg.len == 0: recordingFolder(codetracerDir, traceID) else: outputFolderArg
  let env = readRawEnv()
  let argsShell = args.join " "
  var shellCmd = cmd & " " & argsShell
  let shellArgs = @[cmd].concat(args)

  # For pytest/unittest mode, cmd might be empty since args are passed via pythonTestArgs
  var executable: string
  if pythonTestFramework.len > 0 and cmd.len == 0:
    # Test framework mode - use pytest/unittest as the "executable" for metadata
    executable = pythonTestFramework
  else:
    executable = cmd.split(" ", 1)[0]
    try:
      executable = expandFilename(expandTilde(executable))
    except OsError:
      let foundExe = findTool(executable)
      if foundExe == "":
        errorMessage fmt"Can't find {executable}"
        quit(1)
      else:
        executable = foundExe

  # For test framework mode, use the explicitly set langArg.  `ct record`
  # already recognized the target when it passes `--recognized-lang`
  # (`trace/record_lang_forwarding.nim`): use that answer, `LangUnknown`
  # included, instead of recognizing the same file again.  It is not an
  # explicit language: `languageWasExplicit` below still reads `langArg` only.
  let lang =
    if pythonTestFramework.len > 0: langArg
    elif langArg == LangUnknown and recognizedLang.isSome: recognizedLang.get
    else: detectLang(executable, langArg)
  # echo "in db ", lang, " ", executable
  # LRS-5: an ISA the user stated is enough on its own.  A PolkaVM blob and a
  # Solana program have NO source language to detect -- no extension in
  # `LANGS`, no marker in `detectFolderLang` -- which is why `--lang polkavm`
  # / `--lang solana` was the only way to record one while those were `Lang`
  # members.  With the members gone the spelling names the ISA instead
  # (`targetIsaSpelling`), and an undetermined LANGUAGE is then the truth
  # rather than a failure: it is exactly what `unknown-polkavm-unknown-vm`
  # stores.
  if lang == LangUnknown and isaOverrideArg == tiUnknown:
    if traceKind == "db":
      errorMessage fmt"error: lang unknown: probably an unsupported type of project/extension, or folder/path doesn't exist?"
      quit(1)

  # LRS-2B: the recorder is selected by the ASSESSMENT of the target, not by
  # the `Lang` summary.  `lang` still names what the recording is registered
  # under; the selector — source language, target ISA, recording approach —
  # is what the dispatch table is a function of, and it is what tells a
  # `.nims` (Nim VM, instrumented) from a `.nim` (native, ct-mcr).
  # LRS-5: the `--lang` STRING may have named a target ISA (`polkavm`,
  # `solana`, `wasm`, the wasm aliases).  `ct record` forwards the string and
  # this process re-derives the override from it, so the two agree by
  # construction rather than by a second table.
  let assessment = assessRecordingTarget(
    executable, lang,
    languageWasExplicit = langArg != LangUnknown or isaOverrideArg != tiUnknown,
    isaOverride = isaOverrideArg)
  if assessment.isAmbiguous:
    # Rule K2: two facts that dispatch differently are named, never picked.
    for line in assessment.diagnostics:
      errorMessage "error: " & line
    quit(1)
  # `ct record --backend rr` of a compiled `.nim` arrives here as
  # `--trace-kind rr` (with no `--backend`; `--backend mcr` when MCR was
  # asked for): `ct record` honoured it (`honouringBackend`) and built the
  # program natively, so the selector made here must honour it too.  Made
  # from recognition alone it was `(Nim, native, MCR)` again, and the program
  # was recorded with `ct-mcr` while the user had asked for rr (codetracer-pm
  # issue 2026-11-17 "`ct record --backend rr` made an MCR recording").
  let requestedBackend = if backend.len > 0: backend else: traceKind
  let sel = recorderSelectorFor(assessment, lang).honouringBackend(requestedBackend)
  let tool = recorderToolFor(sel)
  if lang != LangUnknown and not tool.isDeclared:
    # The native family: nothing in the dispatch table describes it, so a
    # `--trace-kind db` request for it has nowhere to go.
    if traceKind == "db":
      errorMessage fmt"error: {lang} not supported currently with db: maybe you need a rr trace for it?"
      quit(1)

  # Every arm below either returns a Trace or quits: the recorders themselves
  # register the recording (``importTrace``), so there is no longer a
  # fall-through ``trace_index.recordTrace`` tail here.  That tail used to be
  # reached only when the ``except`` swallowed a recorder failure, which is
  # exactly the silent-success bug this dispatch rework removes; with the
  # except now fatal, the locals it consumed (exitCode / calltrace /
  # sourceFolders / shellID / calltraceMode / traceDir / env) are dead too.

  if server and serverSupport(sel) == ssUnsupported:
    let inPackage = not developmentCheckout()
    for line in serverUnsupportedMessage(sel, inPackage,
        (if inPackage: serversHere(recordableInPackage()) else: @[])):
      errorMessage line
    quit(1)

  # The folder can be one the user named, with an earlier recording in it.
  heldBefore = recordingFilesIn(outputFolder)
  try:
    if sel.language == slNim and sel.targetIsa in {tiNative, tiNimVm} and
       tool.supported:
      # ``.nim`` / ``.nims`` files dispatch into recordNim, which runs the MCR
      # native-binary flow or the M-nim VM tracer.  The SELECTOR already says
      # which (`tiNative` / `raMcr` versus `tiNimVm` / `raInstrumentedRuntime`),
      # and `requireRecorder(sel)` therefore demands `ct-mcr` only for the
      # compiled flow.  recordNim re-reads the extension for the argv it owns.
      requireRecorder(sel)
      return recordNim(executable, args, outputFolder, traceId)
    elif sel.approach == raVmEmulation and sel.targetIsa in {tiAcir, tiWasm} and
         tool.supported:
      if sel.targetIsa == tiAcir:
        # TODO: base the first arg: source folder for record symbols on
        #   debuginfo or the CTFS meta.dat paths block
        # for noir for now "executable" is the noir folder
        recordSymbols(executable, outputFolder, lang)
      return recordDb(sel, lang, executable, args, backend, outputFolder,
                      stylusTrace, traceId, server = server,
                      noirTestName = noirTestName)
    elif sel.language == slPython and sel.approach == raInstrumentedRuntime and
         tool.supported:
      var activationPathResolved = pythonActivationPath
      if activationPathResolved.len > 0:
        try:
          activationPathResolved = expandFilename(expandTilde(activationPathResolved))
        except OsError:
          discard

      return recordDb(
        sel,
        lang,
        executable,
        args,
        backend,
        outputFolder,
        stylusTrace,
        traceId,
        pythonInterpreter = pythonInterpreter,
        pythonActivationPath = activationPathResolved,
        pythonTestFramework = pythonTestFramework,
        pythonTestArgs = pythonTestArgs,
        server = server)
    elif tool.supported:
      # Every remaining recorder goes through the one dispatch table in
      # trace/recorder_dispatch.nim: Ruby, JavaScript, PHP, Elixir, Erlang,
      # bash, zsh and the twelve blockchain / VM recorders.  PHP, Elixir and
      # Erlang had no arm here at all before the table existed even though
      # language detection produced them and they are marked
      # ``usesMaterializedTraces``, so `ct record app.php` fell through to
      # "ERROR: unsupported trace kind db" and exited 0.
      return recordDb(sel, lang, executable, args, backend, outputFolder,
                      stylusTrace, traceId, server = server)
    elif traceKind == "rr" or traceKind == "ttd":
      if server:
        return recordNativeServer(executable, args, outputFolder, traceId)
      return recordWithCtRrSupport(
        rrSupportPath,
        executable,
        args,
        outputFolder,
        traceId,
        traceKind,
        backend)
    else:
      # The selector is one CodeTracer knows about but has no recorder for
      # (Lua, GDScript's not-yet-shipped engine, or an explicitly-requested
      # retired backend such as ``--lang ruby``).  Say which one and what to
      # do instead, rather than blaming the trace kind — "ERROR: unsupported
      # trace kind db" was the message `ct record app.php` used to print, and
      # it named neither the language nor a remedy.
      sayMissingRecorder(sel, missingArtifacts(sel))
  except CatchableError as recordError:
    # Never fall through to ``recordTrace`` on an exception: that registered a
    # trace for a recording that never happened, and `ct record` then printed
    # a recordingId and exited 0.  Surface the failure instead.
    errorMessage fmt"error: recording {lang.toName} program '{executable}' failed: {recordError.msg}"
    quit(1)

proc exportRecord(
    program: string,
    recordArgs: seq[string],
    # M-REC-3: UUIDv7 recording-id string.
    recordingId: string,
    exportZipPath: string,
    outputFolder: string,
    cleanupOutputFolder: bool) =
  # M-REC-1.5: the legacy trace_db_metadata.json sidecar that used to be
  # bundled into the export zip is gone — the CTFS container's meta.dat
  # is the single source of trace metadata.  Online sharing protocol
  # adjustments (M-REC-8) consume the metadata from the container.
  #
  # outputFolder/
  #   < original files >
  #   trace.ct  (carries meta.dat with recording_id + program + args + workdir)
  #
  # -> zip -> <exportZipPath>
  discard recordingId

  # (alexander):
  #   trying to find full path
  #   a hack: writing first there, otherwise i think expandFilename fails in some cases, when no such file yets
  writeFile(exportZipPath, "")
  let exportZipFullPath = expandFilename(expandTilde(exportZipPath))
  # otherwise zip seems to try to add to it and because it's not a valid archive, it leads to an error
  removeFile(exportZipPath)

  # zip -r <exportZipPath> . # in <outputFolder>
  # changing directory, so we have relative paths
  try:
    zip.zipFolder(outputFolder, exportZipFullPath)
    # echo "OK"
  # let process = startProcess(zipExe(), workingDir=outputFolder, args = @["-r", exportZipFullPath, "."], options={poParentStreams})
  # let code = waitForExit(process)
  except Exception as e:
    echo "error: ", e.msg, " while trying to zip: maybe archive is not created"
    quit(1)
  finally:
    if cleanupOutputFolder:
      # in both cases: success or error
      # echo "cleanup output folder: ", outputFolder
      removeDir outputFolder


proc main*(): Trace =
  # record
  #   [--lang <lang>] [-o/--output-folder <output-folder>]
  #   [--backend <backend>]
  #   [-e/--export <export-zip>] [-c/--cleanup-output-folder]
  #   [-t/--stylus-trace <trace-path>]
  #   [-a/--address <address>] [--socket <socket-path>]
  #   [--trace-kind db/rr/ttd] [--rr-support-path <rr-support-path>]
  #   [--noir-test-name <name>]
  #   <program> [<args>]
  let args = os.commandLineParams()
  if args.len == 0:
    displayHelp()
    return
  var program = ""
  var recordArgs: seq[string]
  var outputFolder = ""
  #var recordArgsIndex = -1
  # M-REC-2: ``traceID`` is now a UUIDv7 recording-id string.
  # Empty means "to be assigned" (newID() is called below).
  var traceID: string = ""
  var lang: Lang = LangUnknown
  var recognizedLang = none(Lang)

  var isExported = false
  var cleanupOutputFolder = false
  var exportZipPath = ""
  var backend = ""
  var stylusTrace = ""
  var address = ""
  var socketPath = ""
  var isExportedWithArg = false
  var pythonInterpreter = ""
  var isaOverride = tiUnknown
    ## LRS-5: the target ISA a `--lang` spelling names, when it names one.
  var traceKind = "db" # by default
  var rrSupportPath = ""
  var server = false
  var pythonTestFramework = ""
  var pythonTestArgs: seq[string] = @[]
  var noirTestName = ""
    ## `--noir-test-name <name>`: trace that Noir test function instead of
    ## `main` (`ct record-test` on a `.nr` file; see `recordTest`).
  var recordingIdFile = ""
    ## Internal `--recording-id-file <path>`: `ct record` on a terminal gives
    ## the recorded program its own streams and reads the id from this file
    ## (`trace/recorder_spawn.nim`).

  # for i, arg in args:
  var i = 0
  while i < args.len:
    var arg = args[i]
    if arg == "-o" or arg == "--output-folder":
      if args.len < i + 2:
        displayHelp()
        return
      createDir args[i + 1]
      outputFolder = expandFilename(expandTilde(args[i + 1]))
      i += 2
    elif arg == "-e" or arg == "--export":
      isExportedWithArg = true
      isExported = true
      if args.len < i + 2:
        displayHelp()
        return
      exportZipPath = args[i + 1]
      i += 2
    elif arg == "-c" or arg == "--cleanup-output-folder":
      cleanupOutputFolder = true
      i += 1
    elif arg == "--server":
      # `ct record --server`: the recorded program is a long-lived server.
      # See trace/recorder_dispatch.nim's ServerSupport for what this changes
      # per language.
      server = true
      i += 1
    elif arg == "--lang":
      if args.len < i + 2:
        displayHelp()
        return
      # LRS-5, at review: refuse an unrecognised spelling here too.  `ct`
      # refuses first and never forwards one, but `db-backend-record` is a
      # program a user can run directly, and falling through to "no language
      # given" is the same silent native recording there.  Both tables are
      # accepted, so `--lang polkavm` / `--lang solana` still pass with no
      # language at all -- which is why this cannot simply test `lang`.
      if not isKnownLangSpelling(args[i + 1]):
        for line in unknownLangSpellingLines(args[i + 1]):
          stderr.writeLine(line)
        quit(1)
      lang = toLang(args[i + 1])
      isaOverride = targetIsaSpelling(args[i + 1])
      i += 2
    elif arg == "--recognized-lang":
      # Internal: `ct record` ran recognition and passes its answer, a
      # `--lang` spelling or `unknown` (`trace/record_lang_forwarding.nim`).
      if args.len < i + 2:
        displayHelp()
        return
      if args[i + 1] == "unknown":
        recognizedLang = some(LangUnknown)
      elif isKnownLangSpelling(args[i + 1]) and toLang(args[i + 1]) != LangUnknown:
        recognizedLang = some(toLang(args[i + 1]))
      else:
        stderr.writeLine("db-backend-record: --recognized-lang names no language: " & args[i + 1])
        quit(1)
      i += 2
    elif arg == "--recording-id-file":
      if args.len() < i + 2:
        displayHelp()
        return
      recordingIdFile = args[i + 1]
      i += 2
    elif arg == "--backend":
      if args.len() < i + 2:
        displayHelp()
        return
      backend = args[i + 1]
      i += 2
    elif arg == "--stylus-trace" or arg == "-t":
      if args.len() < i + 2:
        displayHelp()
        return
      stylusTrace = args[i + 1]
      i += 2
    elif arg == "--python-interpreter":
      if args.len() < i + 2:
        displayHelp()
        return
      pythonInterpreter = args[i + 1]
      i += 2
    elif arg == "--address" or arg == "-a":
      if args.len() < i + 2:
        displayHelp()
        return
      address = args[i + 1]
      i += 2
    elif arg == "--socket":
      if args.len() < i + 2:
        displayHelp()
        return
      socketPath = args[i + 1]
      i += 2
    elif arg == "--trace-kind":
      if args.len() < i + 2:
        displayHelp()
        return
      traceKind = args[i + 1]
      i += 2
    elif arg == "--rr-support-path":
      if args.len() < i + 2:
        displayHelp()
        return
      rrSupportPath = args[i + 1]
      i += 2
    elif arg == "--noir-test-name":
      if args.len() < i + 2:
        displayHelp()
        return
      noirTestName = args[i + 1]
      i += 2
    elif arg == "--pytest":
      # Collect all remaining args as pytest arguments
      pythonTestFramework = "pytest"
      lang = LangPythonDb
      i += 1
      while i < args.len:
        pythonTestArgs.add(args[i])
        i += 1
    elif arg == "--unittest":
      # Collect all remaining args as unittest arguments
      pythonTestFramework = "unittest"
      lang = LangPythonDb
      i += 1
      while i < args.len:
        pythonTestArgs.add(args[i])
        i += 1
    else:
      if program == "":
        program = arg
      else:
        recordArgs.add(arg)
        # recordArgsIndex = 1
      i += 1
      # outputFolder = ""

  # for i in recordArgsIndex ..< args.len:
    # recordArgs.add(args[i])

  traceID = trace_index.newID(test=false)

  # if '.' in program:
  #   var programBinary = ""
  #   if program[0] != '.':
  #     programBinary = rsplit(program, ".", 1)[0]
  #   else:
  #     if '.' in program[1..^1]:
  #       programBinary = "." & rsplit(program[1..^1], ".", 1)[0]
  #   if programBinary.len > 0:
  #     discard runCompiler(
  #       args[0], programBinary, calltrace=true,
  #       traceID=traceID, test=false)


  # What a shell session's events name the command by: the program and its
  # arguments, not this recorder's own options (CodeTracer-Shell.md §7.3).
  let command = (@[program] & recordArgs).join(" ")
  putEnv("CODETRACER_RECORDING", "1")
  let sessionId = loadSessionId()
  let sessionLogPath = scriptSessionLogPath(sessionId)
  let reportFile = getEnv("CODETRACER_SHELL_REPORT_FILE", "")
  let recordsOutputFolder = getEnv("CODETRACER_SHELL_RECORDS_OUTPUT", "")
  let exportFolder = getEnv("CODETRACER_SHELL_EXPORT", "")
  let shellCleanupOutputFolder = getEnv("CODETRACER_SHELL_CLEANUP_OUTPUT_FOLDER", "0") == "1"
  let shellSocket = getEnv("CODETRACER_SHELL_SOCKET", "")
  let shellAddress = getEnv("CODETRACER_SHELL_ADDRESS", "")

  # One recording is one action of a shell session (CodeTracer-Shell.md
  # §2.3, §7.3): this process's id names it, so its working event and its
  # settled one pair up on the session's report file.
  let actionId = getCurrentProcessId()
  let firstLine = loadLine(sessionId, sessionLogPath)

  if shellCleanupOutputFolder:
    cleanupOutputFolder = true

  let binaryName = program.extractFilename()
  discard binaryName  # M-REC-7: binary name is no longer encoded in the
                      # folder name; it lives in the trace_index DB row's
                      # ``program`` column.  Kept extracted in case future
                      # ``ct shell`` logging wants to print it.

  if recordsOutputFolder != "":
    # M-REC-7: folder name is the bare ``recording_id`` (UUIDv7) — the
    # pre-M-REC-7 ``trace-<binaryName>-<id>`` composite duplicated
    # information already stored in the DB row.  See paths.recordingFolder.
    outputFolder = recordingFolder(recordsOutputFolder, traceID)
  else:
    # if empty, it would be constructed in `record` if it receives an empty outputFolder: get from there after `record(..)`
    # otherwise: it's already ready
    discard

  if exportFolder.len > 0:
    isExported = true

  # echo "outputFolder ", outputFolder, " isExported ", isExported, " exportZipPath ", exportZipPath
  # echo "program ", program, " recordArgs ", recordArgs, "lang ", lang

  # echo "recording? ", sessionId, " ", shellSocket, " ", shellAddress

  if socketPath.len == 0: # arg has precedence over env: only if empty, use env
    socketPath = shellSocket
  if address.len == 0:
    address = shellAddress

  let shouldSendEvents = sessionId != -1 or reportFile.len > 0 or
    socketPath.len > 0 and address.len > 0

  # echo "socketPath ", socketPath
  # echo "address ", address
  # echo "shouldSendEvents ", shouldSendEvents

  # A shell session's report file takes the recording's whole story — its
  # working event before, its settled one after — so the Shell pane marks
  # the command while it runs (CodeTracer-Shell.md §7.3).
  let sendAdditionalEvents = reportFile.len > 0
  var traceZipFullPath = ""

  if shouldSendEvents:
    if sendAdditionalEvents:
      markShellTerminal(actionId, "working")
      registerRecordingCommand(
        reportFile, "", "",
        sessionId, actionId, NO_PID, "",
        command, WorkingStatus,
        errorMessage="", firstLine=firstLine, lastLine=firstLine)

  try:
    var trace = record(
      program, recordArgs, "", lang, isaOverride, backend, stylusTrace,
      traceIDRecord=traceID, outputFolderArg=outputFolder,
      traceKind=traceKind, rrSupportPath=rrSupportPath,
      pythonInterpreter=pythonInterpreter,
      pythonTestFramework=pythonTestFramework,
      pythonTestArgs=pythonTestArgs,
      server=server,
      noirTestName=noirTestName,
      recognizedLang=recognizedLang)
    traceId = trace.recordingId
    outputFolder = trace.outputFolder

    createDir(outputFolder)
    if isExported:
      # args override env vars, which exportFolder comes from
      if not isExportedWithArg and exportFolder.len > 0:
        let uuid = $uuid4()
        exportZipPath = exportFolder / fmt"trace-{uuid}.zip"
        createDir(exportFolder)
      exportRecord(program, recordArgs, traceId, exportZipPath, outputFolder, cleanupOutputFolder)

      traceZipFullPath = expandFilename(expandTilde(exportZipPath))

    if shouldSendEvents:
      let lastLine = loadLine(sessionId, sessionLogPath)
      if reportFile.len > 0:
        markShellTerminal(actionId, "ok")
        registerRecordingCommand(
          reportFile, "", "",
          sessionId, actionId, trace.rrPid, traceZipFullPath,
          command, OkStatus,
          errorMessage="", firstLine=firstLine, lastLine=lastLine,
          trace=trace)
      if socketPath.len > 0:
        registerRecordingCommandForCI(
          socketPath, address,
          trace.rrPid, traceZipFullPath, toCLang(trace.lang))

    putEnv("CODETRACER_RECORDING", "")

    let inUiTest = getEnv("CODETRACER_IN_UI_TEST", "") == "1"
    if inUiTest:
      echo fmt"> codetracer: finished with recording id: {traceId}"
    # Marker for caller — M-REC-6 renamed the prefix from ``traceId:`` to
    # ``recordingId:`` to remove the "trace_id" overload across our
    # subprocess plumbing.  The payload is still a UUIDv7 string.
    if recordingIdFile.len > 0:
      # Before the marker, so the two never disagree; a failure here must not
      # fail a recording that is already made and indexed.
      try:
        writeFile(recordingIdFile, traceId & "\n")
      except IOError, OSError:
        stderr.writeLine("warning: could not write the recording id to " &
          recordingIdFile & ": " & getCurrentExceptionMsg())
    if recordedTargetExitCode != 0:
      echo failedProgramNote(recordedTargetExitCode, traceId)
    echo fmt"recordingId:{traceId}"
    # The recorder runs the traced program as a child with
    # ``poParentStreams``, so the child writes directly to our inherited
    # stdout while our own ``echo`` output goes through Nim's buffered
    # ``stdout`` File.  On Windows, when the parent process exits while
    # this buffer still holds the marker lines, the pipe can be torn down
    # before the C runtime's atexit flush completes — the caller then
    # sees truncated output ending at the traced program's last line and
    # never receives the ``recordingId:`` marker.  Flush explicitly so
    # the marker is durably on the pipe before we return/exit.
    flushFile(stdout)
    if recordedTargetExitCode != 0:
      quit(exitCodeToQuitWith(recordedTargetExitCode))
    return trace
  except CatchableError as e:
    if shouldSendEvents and sendAdditionalEvents:
      let lastLine = loadLine(sessionId, sessionLogPath)
      markShellTerminal(actionId, "error")
      registerRecordingCommand(
        reportFile, "", "",
        sessionId, actionId, NO_PID, "",
        command, ErrorStatus,
        errorMessage=e.msg, firstLine=firstLine, lastLine=lastLine)
    echo "error: ", e.msg
    putEnv("CODETRACER_RECORDING", "")
    quit(1)

discard main()
