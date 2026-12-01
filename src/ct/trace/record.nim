import std/[os, osproc, streams, strutils, sequtils, strtabs, strformat, json, options],
  multitrace,
  native_backend_selection,
  record_assessment, recorder_dispatch, portable_route, recorder_env,
  recorder_output, recorder_spawn, record_lang_forwarding,
  ../../common/[ lang, paths, types, trace_index, config, ct_logging,
                 ct_state_dir ],
  ../utilities/[language_detection ],
  ../cli/build,
  ../online_sharing/upload,
  ../globals

proc stripEnclosingQuotes(value: string): string =
  ## Remove a single layer of matching quotes from ``value`` if present.
  if value.len >= 2:
    let first = value[0]
    let last = value[^1]
    if (first == '"' and last == '"') or (first == '\'' and last == '\''):
      return value[1..^2]
  value

proc resolveInterpreterCandidate(candidate: string): string =
  ## Best-effort resolution of an interpreter command or path to an absolute path.
  var trimmed = candidate.strip()
  if trimmed.len == 0:
    return ""

  trimmed = stripEnclosingQuotes(trimmed)
  trimmed = expandTilde(trimmed)

  let hasPathSeparator = trimmed.contains({'/', '\\'})
  if hasPathSeparator or trimmed.startsWith("."):
    try:
      if fileExists(trimmed):
        if trimmed.isAbsolute():
          return trimmed
        else:
          return absolutePath(trimmed)
    except CatchableError:
      discard

  let direct = findExe(trimmed, followSymlinks=false)
  if direct.len > 0:
    return direct

  let wsIdx = trimmed.find({' ', '\t'})
  if wsIdx != -1:
    let head = trimmed[0 ..< wsIdx]
    let headResolved = findExe(head, followSymlinks=false)
    if headResolved.len > 0:
      return headResolved

  ""

proc resolvePythonInterpreter(): tuple[path: string, error: string] =
  ## Resolve the Python interpreter by inspecting common environment variables and PATH.
  ## Authoritative overrides (env vars) must point to a valid interpreter; otherwise we surface the failure.
  let envCandidates = @[
    "CODETRACER_PYTHON_INTERPRETER",
    "PYTHON_EXECUTABLE",
    "PYTHONEXECUTABLE",
    "PYTHON"
  ]

  for envName in envCandidates:
    let value = getEnv(envName, "")
    if value.len > 0:
      let resolved = resolveInterpreterCandidate(value)
      if resolved.len > 0:
        return (resolved, "")
      else:
        let trimmedValue = value.strip()
        let presentedValue = if trimmedValue.len > 0: trimmedValue else: value
        return ("", fmt"{envName} is set to '{presentedValue}' but it does not resolve to a Python interpreter. Update the variable or unset it to fall back to PATH detection.")

  for binary in ["python3", "python", "py"]:
    let resolved = resolveInterpreterCandidate(binary)
    if resolved.len > 0:
      return (resolved, "")

  ("", "")

type PythonRecorderCheckStatus = enum
  recorderPresent,
  recorderMissing,
  recorderError

proc checkPythonRecorder(interpreter: string): tuple
    [status: PythonRecorderCheckStatus, version: string, diagnostics: string] =
  ## Run a short Python snippet to ensure codetracer_python_recorder is importable.
  const checkPrefix = "CODETRACER_PYTHON_RECORDER_CHECK::"
  let script = """
import importlib, importlib.util, json, sys, traceback

result = {"status": "ok", "version": ""}
try:
    spec = importlib.util.find_spec("codetracer_python_recorder")
    if spec is None:
        result["status"] = "missing"
    else:
        module = importlib.import_module("codetracer_python_recorder")
        version = getattr(module, "__version__", "")
        if isinstance(version, str):
            result["version"] = version
        else:
            result["version"] = repr(version)
except Exception as exc:
    result["status"] = "error"
    result["error"] = repr(exc)
    result["traceback"] = traceback.format_exc()

print("CODETRACER_PYTHON_RECORDER_CHECK::" + json.dumps(result))
if result["status"] == "ok":
    sys.exit(0)
elif result["status"] == "missing":
    sys.exit(3)
else:
    sys.exit(4)
"""
  let process = startProcess(
    interpreter,
    args = @["-c", script],
    options = {poStdErrToStdOut})
  let (lines, exitCode) = process.readLines

  var payload = ""
  for line in lines:
    if line.startsWith(checkPrefix):
      if line.len > checkPrefix.len:
        payload = line[checkPrefix.len .. ^1]
      else:
        payload = ""

  var status = recorderError
  var version = ""
  var diagnostics = ""

  if payload.len > 0:
    try:
      let node = parseJson(payload)
      if node.kind == JObject:
        let statusStr = if node.hasKey("status") and node["status"].kind == JString:
            node["status"].getStr()
          else:
            ""
        case statusStr
        of "ok":
          status = recorderPresent
        of "missing":
          status = recorderMissing
        else:
          status = recorderError

        if node.hasKey("version") and node["version"].kind == JString:
          version = node["version"].getStr()

        if node.hasKey("error") and node["error"].kind == JString:
          diagnostics = node["error"].getStr()
        if node.hasKey("traceback") and node["traceback"].kind == JString:
          let tb = node["traceback"].getStr()
          if diagnostics.len > 0:
            diagnostics.add("\n")
          diagnostics.add(tb)
    except CatchableError as parseError:
      diagnostics = "Failed to parse recorder check output: " & parseError.msg & "\nPayload: " & payload
  else:
    diagnostics = lines.join("\n")

  if status == recorderPresent and exitCode == 0:
    return (recorderPresent, version, diagnostics)
  elif status == recorderMissing and exitCode == 3:
    return (recorderMissing, version, diagnostics)
  elif status == recorderError:
    if diagnostics.len == 0:
      diagnostics = lines.join("\n")
    return (recorderError, version, diagnostics)
  else:
    let combined = if diagnostics.len > 0: diagnostics else: lines.join("\n")
    return (recorderError, version, combined)

proc storeTraceFolderInfoForPid(traceId: string, traceFolder: string, pid: int) =
  ## M-REC-2: ``traceId`` is now a UUIDv7 recording-id string.
  let pidFolder = codetracerTmpPath / fmt"source-folders-{pid}"
  createDir(pidFolder)
  writeFile(pidFolder / fmt"trace-{traceId}", traceFolder)

proc recordInternal(exe: string, args: seq[string], withDiff: string, storeTraceFolderForPid: int, upload: bool): Trace =
  # let env = if configPath.len > 0:
  #     setupEnv(configPath)
  #   else:
  #     var env = newStringTable(modeStyleInsensitive)
  #     for name, value in envPairs():
  #       env[name] = value
  #     env
  # On a terminal the recorded program gets ct's own streams (a TUI needs
  # them); otherwise the recorder's merged output is relayed as before.
  let (lines, exCode) = runRecorder(exe, args, ctHasTerminal(), codetracerTmpPath)
  # Flush the relayed recorder output (which ends with the
  # ``recordingId:`` marker) so it durably reaches our caller before
  # ``ct`` exits — see the matching note in ``db_backend_record.nim``.
  flushFile(stdout)

  if exCode == 0:
    # M-REC-6: stdout marker renamed from ``traceId:`` to
    # ``recordingId:`` to stop overloading "trace_id" with our local
    # recording identity.  The payload is still a UUIDv7 string.  Both
    # the writer (in ``record.nim`` / ``db_backend_record.nim``) and
    # every reader in the tree flip atomically — there is no legacy
    # ``traceId:`` parser path.
    #
    # The marker is NOT reliably the last line of the recorder's output:
    # ``db-backend-record`` runs the traced program as a child whose
    # stdout is merged in via ``poStdErrToStdOut``.  When the traced
    # program prints a trailing banner/separator (e.g. the sudoku board
    # followed by a row of dashes) the child's final flush can land
    # *after* the ``recordingId:`` marker.  ``recordingIdFromLines`` scans
    # every captured line (last occurrence wins) rather than assuming
    # ``lines[^1]`` — the old ``lines[^1]`` form also crashed outright when
    # the recorder produced no output at all.
    let traceId = recordingIdFromLines(lines)
    if traceId.len > 0:
      result = trace_index.find(traceId, test=false)

      if withDiff.len > 0:
        # makeMultitrace(@[traceId], withDiff, fmt"multitrace-with-diff-for-trace-{traceId}.zip")
        addDiffToTrace(result, withDiff)

      if storeTraceFolderForPid > 0:
        storeTraceFolderInfoForPid(traceId, result.outputFolder, storeTraceFolderForPid)

      if upload:
        # ct-remote must add its default organization if it exists
        # if not, for now there is not an org arg for ct record yet
        let org = none(string)
        # IMPORTANT: currently this calls ct-remote and leaves the output mostly to it
        # and after this directly exists the program
        # we assume this is ok, as ct record --upload .. is a bit like
        # ct record + ct upload
        discard uploadTrace(result, org)
    else:
      echo "ERROR: maybe something wrong with record; couldn't read trace id after recording"
      quit(1)
  else:
    # The recorder failed and has already explained why on the stream we
    # relayed above.  `ct record` used to return nil here and then exit 0,
    # so `ct record app.php` reported "ERROR: unsupported trace kind db" with
    # a SUCCESS status — invisible to any script or CI job checking `$?`.
    # Propagate the recorder's own exit code instead.
    quit(exCode)

proc nativeRecordingBackendForHost(requested: string; lang: Lang): string =
  ## MCR is the default native recorder. Linux can explicitly select RR,
  ## Windows can explicitly select TTD, and macOS always uses MCR.
  ##
  ## NTR-2 / Q6: a value this host cannot honour is now a **hard error before
  ## any recording starts**, not a silent coercion to `mcr`.  The rule itself
  ## is a pure function of `(requested, host)` in
  ## `native_backend_selection.nim` so every host's row can be asserted from
  ## any host; this wrapper is the only place the compile-time host and the
  ## exit live.
  let selection =
    resolveNativeRecordingBackend(requested, hostRecordingPlatform(), lang)
  if not selection.ok:
    for line in selection.errorLines:
      stderr.writeLine(line)
    quit(1)
  # Not a refusal: the desktop's `db` sentinel arriving on the native path.
  # stderr, so this line does not add to what `ct record`'s stdout carries
  # beside the `recordingId:` marker the GUI and `recordTest` parse.  (stdout is
  # not clean either way — `recordInternal` relays the recorder's merged output
  # onto it — but the parser scans for the marker rather than reading the last
  # line, so both stay safe.)
  for line in selection.noteLines:
    stderr.writeLine(line)
  selection.backend

proc nativeReplayTraceKindForBackend(backend: string): string =
  ## The replay/import layer still treats native MCR CTFS recordings as the
  ## native replay-worker family rather than materialized DB traces.
  if backend == "ttd": "ttd" else: "rr"

proc isExistingExecutable(path: string): bool =
  if not fileExists(path):
    return false
  try:
    fpUserExec in getFilePermissions(path)
  except OSError:
    false

proc record*(lang: string,
             outputFolder: string,
             exportFile: string,
             stylusTrace: string,
             address: string,
             socketPath: string,
             recordBackend: string,
             withDiff: string,
             storeTraceFolderForPid: int,
             upload: bool,
             useInterpose: bool,
             program: string,
             args: seq[string],
             server: bool = false,
             portable: bool = false): Trace =
  # NTR-2: recognize ONCE and carry the result along this invocation's own call
  # chain.  That is ordinary parameter passing, not a cache — Q7 decided there
  # is no cache, and nothing here is persisted, so there is no invalidation
  # question and an mtime-preserving rebuild cannot make a stale answer look
  # confident.
  #
  # `recognized.recognitionRan` is false when `--lang` was given (Q8: the
  # recognizer is not spawned at all) or when the folder/extension signal
  # answered first.  A consumer of the carried result must read a missing
  # `components` / `format` / `interpreter` / `debug_info` as "not computed",
  # never as "the target had none".  Recording those into trace metadata is
  # NTR-3; NTR-2 carries them and does not swallow them.
  # LRS-4 / design Q6: `--lang ruby` names the working Ruby recorder, and the
  # spelling that used to be the only way to reach it, `ruby(db)`, is a
  # deprecated alias -- accepted, announced once on stderr (stdout carries
  # the `recordingId:` marker other parts of the product parse), recorded
  # exactly as `ruby` would be.  Only THIS process prints the note: the
  # forwarded `--lang` reaches `db-backend-record` too, whose stderr is
  # relayed onto our stdout, so a second note there would land in the wrong
  # stream.
  # LRS-5, at review: an unrecognised `--lang` is REFUSED, not ignored.
  # `toLang` answers `LangUnknown` for a spelling it does not have and
  # `detectTarget` reads `LangUnknown` as "no language was given", so
  # `--lang typo ./crate` used to behave exactly like `ct record ./crate` --
  # a native recording under a flag that asked for something else, with no
  # diagnostic and a zero exit.  Measured on the built binary: the two
  # invocations produced byte-identical output.  `--backend` was settled the
  # same way (`record_backend_selection_test.nim`, `ct-mcr/record.md`:
  # "refuse to start when the requested configuration cannot be honored").
  # `isKnownLangSpelling` accepts both tables, so `--lang polkavm` /
  # `--lang solana` -- which name a target ISA and no language -- still pass.
  if lang.len > 0 and not isKnownLangSpelling(lang):
    for line in unknownLangSpellingLines(lang):
      stderr.writeLine(line)
    quit(1)
  let deprecationNote = deprecatedLangSpellingNote(lang)
  if deprecationNote.len > 0:
    stderr.writeLine(deprecationNote)
  let recognized = detectTarget(program, toLang(lang))
  let detectedLang = recognized.lang
  if recognized.recognitionRan and recognized.recognition.isSome:
    let recognition = recognized.recognition.get
    var summary = "recognition: kind=" & recognition.kind &
      " components=" & $recognition.components.len &
      " diagnostics=" & $recognition.diagnostics.len
    if recognition.format.isSome:
      summary.add(" container=" & recognition.format.get.container)
    if recognition.recommended.isSome:
      summary.add(" recommended-backend=" & recognition.recommended.get.backend)
    # Ridden on the shipping CODETRACER_LOG_LEVEL rather than on Q10's `-vv`,
    # which does not exist yet (see the NTR-2 report and §9 Q10).  This is a
    # trace of the carry, not the user-facing diagnostics display NTR-3 owes.
    debugPrint summary

  # LRS-2B: the ROUTE — through the dispatch table in db-backend-record, or
  # through the native `ct-native-replay` path — is decided by the assessment
  # of the target, not by `usesMaterializedTraces(detectedLang)`.  That
  # predicate is a replay-side summary over one `Lang` value and cannot see
  # that a `.nims` and a `.nim` are two recorders, or that Lua has none; the
  # assessment can, and `isDeclared` is the exact question this branch asks:
  # "does the dispatch table have anything to say about this target?"
  # LRS-5: a `--lang` spelling may name a target ISA rather than (or beside)
  # a language -- `polkavm`, `solana`, `wasm`, and the four deprecated wasm
  # aliases.  Carried as an explicit override so those targets keep the route
  # the deleted `LangPolkavm` / `LangSolana` members used to give them.
  let isaOverride = targetIsaSpelling(lang)
  let assessment = assessRecordingTarget(
    program, detectedLang, languageWasExplicit = lang != "",
    isaOverride = isaOverride)
  if assessment.isAmbiguous:
    # Rule K2: two facts that dispatch differently are named, never picked.
    for line in assessment.diagnostics:
      stderr.writeLine("error: " & line)
    quit(1)
  # `--backend rr` / `ttd` for a compiled `.nim` (`honouringBackend`).
  let recorderSel = recorderSelectorFor(assessment, detectedLang).honouringBackend(recordBackend)
  let viaDispatchTable = recorderToolFor(recorderSel).isDeclared
  debugPrint "assessment: kind=" & assessment.kind.specificKinds.join(",") &
    " family=" & token(assessment.kind.family) &
    " isa=" & token(assessment.targetIsa) &
    " approach=" & token(assessment.recordingApproach) &
    " toolchain=" & token(assessment.toolchain) &
    " via-dispatch-table=" & $viaDispatchTable

  # NTR-2 / Q6: resolve `--backend` HERE — after recognition, before any build,
  # any recorder spawn and any trace-folder creation — so a value this host
  # cannot honour is refused before the command does any work, and is refused
  # for the reason the user actually got wrong rather than being reported as a
  # missing ct-native-replay installation.
  #
  # It is scoped to the native path on purpose.  For a language with a
  # dedicated recorder `--backend` names nothing the recorder can act on and
  # has never been consulted; the desktop welcome screen relies on that, and
  # sends `--backend db` for every recording whose target it did not classify
  # as native (src/frontend/viewmodel/viewmodels/welcome_screen_vm.nim's
  # `effectiveRecordBackend` -> `recordBackendWireName` ->
  # src/frontend/index/traces.nim:1066,1199).  That the flag is still ignored
  # there is a SEPARATE gap, recorded in the design document, not closed here.
  #
  # Scoping alone is NOT sufficient, which the NTR-2 review measured against
  # the shipped binary: the GUI's classification and the core's routing are
  # different functions and they disagree, so `--backend db` also reaches
  # the branch below for `myapp.bin` (`recordTargetAuto` in the GUI, `LangC`
  # here).  The `db` sentinel is therefore handled inside
  # `resolveNativeRecordingBackend` rather than being refused as a
  # misspelling; see `MaterializedBackendNames`.  A bare `.lua` script still
  # reaches it too: `.lua` is not in `LANGS`, so it resolves to `LangUnknown`
  # and takes the native path exactly as before LRS-2B.  Only `--lang lua`
  # reaches the DECLARED-unsupported dispatch-table arm instead.
  let nativeBackend =
    if viaDispatchTable:
      ""
    else:
      nativeRecordingBackendForHost(recordBackend, detectedLang)

  # `--portable` (codetracer-specs CLI/ct/record.md, "Portable traces"): decided
  # here, with the backend known and before anything is built, spawned or
  # created, so a backend that cannot honour it refuses by name and records
  # nothing.  See `portable_route.nim` for why MCR receives it through
  # `CT_PORTABLE` rather than as a flag.
  let portableDecision = portableRoute(viaDispatchTable,
    displayName(recorderSel), nativeBackend, portable,
    getEnv(PortableEnvVar, ""), upload)
  if portableDecision.refusal.len > 0:
    for line in portableDecision.refusal:
      echo line
    quit(1)
  for line in portableDecision.warning:
    stderr.writeLine(line)
  for (k, v) in portableDecision.env:
    putEnv(k, v)
  if portableDecision.implied.len > 0:
    stderr.writeLine("note: " & portableDecision.implied &
      " implies --portable: the trace carries the files it needs to replay " &
      "on another machine")
  var outputFolderValue = outputFolder
  var programToRecord = program
  var nimcachePath = ""
  var pargs: seq[string] = @[]
  # The user's `--lang`, or what `detectTarget` recognized above as
  # `--recognized-lang`, so `db-backend-record` does not recognize the same
  # file again in its own process (`record_lang_forwarding.nim`; NTR §9 Q7 as
  # revised 2026-11-05).
  pargs.add(forwardedLangArgs(lang, recognized.recognitionRan, detectedLang))
  if outputFolderValue != "" and outputFolderValue != ".":
    # `ct record -o .ct/runs/<run>` is the documented DeepReview workflow:
    # `.ct/` must be git-ignored before the recorder writes into it (see
    # `common/ct_state_dir.nim`).
    let guardError = guardCtStateWrite(outputFolderValue)
    if guardError.len > 0:
      stderr.writeLine("error: " & guardError)
      quit(1)
    pargs.add("-o")
    pargs.add(outputFolderValue)
  if exportFile != "":
    pargs.add("-e")
    pargs.add(exportFile)
  if stylusTrace != "":
    pargs.add("--stylus-trace")
    pargs.add(stylusTrace)
  if address != "":
    pargs.add("--address")
    pargs.add(address)
  if socketPath != "":
    pargs.add("--socket")
    pargs.add(socketPath)
  if server:
    pargs.add("--server")

  if recorderSel.language == slPython and
     recorderSel.approach == raInstrumentedRuntime:
    let (pythonInterpreter, resolverError) = resolvePythonInterpreter()
    if resolverError.len > 0:
      echo "error: " & resolverError
      quit(1)
    if pythonInterpreter.len == 0:
      echo "error: Python interpreter not found. Set CODETRACER_PYTHON_INTERPRETER or ensure `python` is on PATH."
      quit(1)

    let checkResult = checkPythonRecorder(pythonInterpreter)
    case checkResult.status
    of recorderPresent:
      discard
    of recorderMissing:
      echo "error: Python module `codetracer_python_recorder` is not installed for interpreter: " & pythonInterpreter
      if checkResult.diagnostics.len > 0:
        echo checkResult.diagnostics
      echo "help: Install it in that environment with `python -m pip install codetracer_python_recorder`"
      echo "help: Or point CodeTracer at a different interpreter via CODETRACER_PYTHON_INTERPRETER=/path/to/python"
      quit(1)
    of recorderError:
      echo "error: Failed to import `codetracer_python_recorder` using interpreter: " & pythonInterpreter
      if checkResult.diagnostics.len > 0:
        echo checkResult.diagnostics
      else:
        echo "help: Inspect the interpreter output above for details."
      echo "help: Ensure the package is installed and the environment activates correctly before running `ct record`."
      quit(1)

    pargs.add("--python-interpreter")
    pargs.add(pythonInterpreter)

  if KindWasmCargoProject in assessment.kind.specific:
    # WASM Cargo project (the assessment read `wasm32` out of
    # `.cargo/config.toml`): build with the wasm32-wasip1 target, then record
    # the .wasm binary.  This used to key on `detectedLang in {LangRustWasm,
    # LangCppWasm}` — the ISA welded onto the language; LRS-5's second
    # deletion round removed both members and this branch is unchanged.
    let buildProcess = osproc.execProcess(
      "cargo",
      workingDir = program,
      args = @["build", "--target", "wasm32-wasip1"],
      options = {poUsePath, poStdErrToStdOut})
    # Read the package name from Cargo.toml to find the .wasm binary.
    var pkgName = ""
    for line in readFile(program / "Cargo.toml").splitLines:
      if line.strip.startsWith("name"):
        let parts = line.split("=", 1)
        if parts.len == 2:
          pkgName = parts[1].strip.strip(chars = {'"', '\''})
          break
    if pkgName.len == 0:
      echo "error: could not determine package name from Cargo.toml"
      quit(1)
    # Replace hyphens with underscores (Cargo convention for binary names).
    let binaryName = pkgName.replace('-', '_')
    let wasmPath = program / "target" / "wasm32-wasip1" / "debug" / (binaryName & ".wasm")
    if not fileExists(wasmPath):
      echo "error: WASM build failed or binary not found at: ", wasmPath
      echo buildProcess
      quit(1)
    programToRecord = wasmPath
  elif not viaDispatchTable:
    # Match `ct run` behavior for RR-based languages by building first.
    # M-REC-7: folder name is the bare ``recording_id`` (UUIDv7) — see paths.recordingFolder.
    if detectedLang == LangNim and outputFolderValue.len == 0:
      let traceID = trace_index.newID(test=false)
      outputFolderValue = recordingFolder(codetracerShareFolder, traceID)
      createDir(outputFolderValue)
      nimcachePath = outputFolderValue / "nimcache"
      # Ensure the output folder is passed to the recorder after we create it.
      pargs.add("-o")
      pargs.add(outputFolderValue)
    elif detectedLang == LangNim and nimcachePath.len == 0:
      # A named output folder keeps the build's nimcache too: its macro
      # source maps are copied out of it below.
      createDir(outputFolderValue)
      nimcachePath = outputFolderValue / "nimcache"
    if isExistingExecutable(program):
      programToRecord = program
    else:
      programToRecord = build(program, "", nimcachePath)
      # The Nim compiler's macro source maps belong at the recording's root,
      # where the replay reads them (`macro_sourcemap.rs`); the MCR route
      # copies them the same way (`db_backend_record.copyMacroSourcemaps`).
      # Without them an rr recording of a Nim program answers every Toggle
      # Macro Expansion with nothing.
      if detectedLang == LangNim and nimcachePath.len > 0 and dirExists(nimcachePath):
        for (kind, source) in walkDir(nimcachePath):
          let name = source.extractFilename
          if kind == pcFile and name.startsWith("macro_sourcemap") and
              name.endsWith(".json"):
            copyFile(source, outputFolderValue / name)

  pargs.add(programToRecord)
  if args.len != 0:
    pargs = concat(pargs, args)

  # echo "detected lang ", detectedLang
  # TODO: eventually maybe simplify how this works
  # currently recording from startup screen form(index.nim)
  # calls `ct record` which calls another process and we need to
  # map correctly our `ct record` pid to the trace id
  # that's why we pass it as an env var to the process that
  # actually records in sqlite (except if in tup build
  # we already pass it from ct_wrapper)
  #
  # eventually Dimo/Petar want to simplify this to maybe
  # directly read the traceId from the record process output
  if getEnv("CODETRACER_WRAPPER_PID", "").len == 0:
    putEnv("CODETRACER_WRAPPER_PID", $getCurrentProcessId())

  if viaDispatchTable:
    if useInterpose:
      # The interpose recorder is graphics-API specific and lives in
      # the MCR backend.  A dedicated recorder (e.g. Python's) cannot honour
      # --use-interpose, so fail fast rather than silently dropping the flag.
      echo "error: --use-interpose is only supported for native MCR recordings; "
      echo "  the detected language (" & $detectedLang & ") is recorded by a dedicated recorder (" &
        token(recorderSel.approach) & ")."
      quit(1)
    return recordInternal(
      dbBackendRecordExe,
      pargs.concat(@["--trace-kind", "db"]),
      withDiff,
      storeTraceFolderForPid,
      upload)
  else:
    let ctConfig = loadConfig(folder=getCurrentDir(), inTest=false)
    if ctConfig.rrBackend.enabled:
      # `nativeBackend` was resolved (and an unhonourable `--backend` already
      # refused) right after recognition, above.
      let traceKind = nativeReplayTraceKindForBackend(nativeBackend)
      if useInterpose and nativeBackend != "mcr":
        echo "error: --use-interpose requires the MCR backend; current backend is '" & nativeBackend & "'."
        echo "  Pass --backend=mcr explicitly or unset --use-interpose."
        quit(1)
      var nativeArgs =
        pargs.concat(@["--trace-kind", traceKind,
                       "--rr-support-path", ctConfig.rrBackend.path])
      if nativeBackend == "mcr":
        nativeArgs = nativeArgs.concat(@["--backend", "mcr"])
        if useInterpose:
          # Forwarded through the environment (`recorder_env.nim`): appended
          # here as `--interpose` it travelled behind `--` to the recorded
          # program, and the recorder never saw it.
          let fwd = recorderForwarding(["--use-interpose"])
          if fwd.refusal.len > 0:
            for line in fwd.refusal: echo line
            quit(1)
          for (k, v) in fwd.env:
            putEnv(k, v)
      return recordInternal(
        dbBackendRecordExe,
        nativeArgs,
        withDiff,
        storeTraceFolderForPid,
        upload)
    else:
      let guidance = rrBackendMissingGuidanceLines()
      echo fmt"Assuming recording language {detectedLang}:"
      for line in guidance:
        echo "  " & line
      quit(1)

proc nimPackageRoot*(sourcePath: string): string =
  ## The Nim package `sourcePath` belongs to: the nearest folder at or above
  ## its own that holds a `.nimble` file, `nim.cfg` or `config.nims`. "" when
  ## there is none (a lone file, compiled where it is).
  var dir = sourcePath.parentDir
  while dir.len > 0:
    if fileExists(dir / "nim.cfg") or fileExists(dir / "config.nims"):
      return dir
    try:
      for kind, entry in walkDir(dir, relative = true):
        if kind in {pcFile, pcLinkToFile} and entry.endsWith(".nimble"):
          return dir
    except OSError:
      discard
    let parent = dir.parentDir
    if parent == dir:
      break
    dir = parent
  ""

proc recordTest*(testName: string, path: string, line: int, column: int, withDiff: string, storeTraceFolderForPid: int) =
  # TODO: not sure about wasm, for now not supported for tests
  let fullPath = expandFileName(expandTilde(path))
  let lang = detectLangFromPath(fullPath)
  if lang == LangNim:
    # NIM `std/unittest`: the test file is a program whose arguments select
    # the tests it runs (`<suite>::<test>`, the selector the Test Results
    # pane and `ct test` give it). So a single test is recorded exactly as
    # `ct record <file> -- <selector>` records it: the same compile (in
    # `db-backend-record`), the same native backend choice, the same import.
    # Nothing about how a Nim program is built or recorded is copied here.
    #
    # The compile runs in the package root (the nearest folder above the
    # file with a `.nimble` file, `nim.cfg` or `config.nims`), where the
    # package's paths are written relative to. A failing test is still a
    # recording: that is the recording a user opens to see why it failed.
    let projectRoot = nimPackageRoot(fullPath)
    let previousDir = getCurrentDir()
    if projectRoot.len > 0:
      setCurrentDir(projectRoot)
    if getEnv("CODETRACER_WRAPPER_PID", "").len == 0:
      putEnv("CODETRACER_WRAPPER_PID", $getCurrentProcessId())
    let selectorArgs = if testName.len > 0: @[testName] else: @[]
    let trace = record(lang = "nim", outputFolder = "", exportFile = "",
                       stylusTrace = "", address = "", socketPath = "",
                       recordBackend = "", withDiff = withDiff,
                       storeTraceFolderForPid = storeTraceFolderForPid,
                       upload = false, useInterpose = false,
                       program = fullPath, args = selectorArgs)
    setCurrentDir(previousDir)
    if trace.isNil:
      echo "error: the Nim test " & testName & " in " & fullPath &
        " was not recorded."
      quit(1)
    echo fmt"recordingId:{trace.recordingId}"
    quit(0)
  # Same route question as `record` above, asked of the same assessment.
  if not recorderToolFor(assessedSelector(fullPath, lang)).isDeclared:
    let ctConfig = loadConfig(folder=getCurrentDir(), inTest=false)
    if ctConfig.rrBackend.enabled:
      # assume `Lang<Name/Label>'
      let langAsText = if ($lang).len > 4: ($lang)[4..^1] else: "Unknown"
      # pass our own `ct` path as well, so the recorder can use `ct` to record the test after building it
      var args = @[
        "record-test",
        testName, fullPath, $line, $column,
        langAsText, ctAppFilename()
      ]
      if withDiff.len > 0:
        args.add("--with-diff")
        args.add(withDiff)
      args.add("--store-trace-folder-for-pid")
      args.add($storeTraceFolderForPid)

      let output = execProcess(
        ctConfig.rrBackend.path,
        args = args,
        options = {poEchoCmd})
      # M-REC-6: stdout-marker renamed to ``recordingId:``.
      let traceId = recordingIdFromOutput(output)
      if traceId.len > 0:
        let trace = trace_index.find(traceId, test=false)
        writeFile(trace.outputFolder / "custom-entrypoint.txt", testName)

        echo output
        quit(0)

      echo output
      quit(1)
      #let exitCode = waitForExit(process)
      #quit(exitCode)
    else:
      let guidance = rrBackendMissingGuidanceLines()
      echo fmt"Assuming recording language {lang}:"
      for line in guidance:
        echo "  " & line
      quit(1)
  elif assessedSelector(fullPath, lang).targetIsa == tiAcir:
    # NOIR: `nargo trace --test-name <test>` in the package, through the SAME
    # route `ct record <package>` takes — `db-backend-record`, whose
    # `recorderInvocation` builds the nargo argv (`--noir-test-name` becomes
    # `RecorderOptions.noirTestName`) and whose `importTrace` registers the
    # recording. Nothing about how a Noir trace is made or imported is copied
    # here; only the test name is new.
    #
    # `testName` is whatever the caller holds: the catalog's fully-qualified
    # selector (`tests::test_main`, the Test Results pane's rows) or the bare
    # function name (the editor's text scan). nargo resolves both the way
    # `nargo debug --test-name` does — substring, then the exact last `::`
    # segment when several match — so neither is rewritten here.
    let packageDir = noirPackageRoot(fullPath)
    if packageDir.len == 0:
      echo "error: " & fullPath & " is not inside a Noir package: no " &
        NoirPackageManifest & " was found in its directory or any above it, " &
        "so there is no crate for nargo to trace the test in."
      quit(1)
    if getEnv("CODETRACER_WRAPPER_PID", "").len == 0:
      putEnv("CODETRACER_WRAPPER_PID", $getCurrentProcessId())
    let trace = recordInternal(
      dbBackendRecordExe,
      @["--noir-test-name", testName, "--trace-kind", "db", packageDir],
      withDiff,
      storeTraceFolderForPid,
      upload=false)
    if trace.isNil:
      echo "error: nargo traced the test " & testName & ", but no recording " &
        "was registered for it."
      quit(1)
    echo fmt"recordingId:{trace.recordingId}"
    quit(0)
  elif lang == LangPythonDb:
    # Python test recording using pytest
    let (pythonInterpreter, resolverError) = resolvePythonInterpreter()
    if resolverError.len > 0:
      echo "error: " & resolverError
      quit(1)
    if pythonInterpreter.len == 0:
      echo "error: Python interpreter not found. Set CODETRACER_PYTHON_INTERPRETER or ensure `python` is on PATH."
      quit(1)

    let checkResult = checkPythonRecorder(pythonInterpreter)
    case checkResult.status
    of recorderPresent:
      discard
    of recorderMissing:
      echo "error: Python module `codetracer_python_recorder` is not installed for interpreter: " & pythonInterpreter
      if checkResult.diagnostics.len > 0:
        echo checkResult.diagnostics
      echo "help: Install it in that environment with `python -m pip install codetracer_python_recorder`"
      quit(1)
    of recorderError:
      echo "error: Failed to import `codetracer_python_recorder` using interpreter: " & pythonInterpreter
      if checkResult.diagnostics.len > 0:
        echo checkResult.diagnostics
      quit(1)

    # Build pytest node ID: path::testName
    let pytestNodeId = fullPath & "::" & testName

    # Build arguments for db_backend_record
    # Note: --trace-kind must come BEFORE --pytest since --pytest captures all remaining args
    var pargs: seq[string] = @[]
    pargs.add("--lang")
    pargs.add("python")
    pargs.add("--python-interpreter")
    pargs.add(pythonInterpreter)
    pargs.add("--trace-kind")
    pargs.add("db")
    # Pass pytest arguments: --pytest <node_id> (must be last, captures remaining args)
    pargs.add("--pytest")
    pargs.add(pytestNodeId)
    pargs.add("-v")  # Verbose output for better test feedback

    if getEnv("CODETRACER_WRAPPER_PID", "").len == 0:
      putEnv("CODETRACER_WRAPPER_PID", $getCurrentProcessId())

    let trace = recordInternal(
      dbBackendRecordExe,
      pargs,
      withDiff,
      storeTraceFolderForPid,
      upload=false)

    if not trace.isNil:
      # M-REC-6: stdout marker renamed to ``recordingId:``.
      echo fmt"recordingId:{trace.recordingId}"
      quit(0)
    else:
      echo "error: Failed to record pytest test"
      quit(1)
  else:
    echo fmt"Assuming recording language {lang}: currently `ct record-test` not supported for this db-based language"
    quit(1)
