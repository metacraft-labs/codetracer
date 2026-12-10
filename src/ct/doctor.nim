## ``ct doctor`` -- can ``ct record`` record each language on this machine?
##
## The command answers that question per language and as a whole, for people
## and for CI:
##
## * ``ct doctor`` probes every language ``ct record`` can record (the
##   recorder languages of ``SUPPORTED_LANGS`` and the three target ISAs
##   ``--lang`` names on their own: ``wasm``, ``polkavm``, ``solana``);
##   ``ct doctor <lang>``, ``--lang <lang>`` or ``CODETRACER_LANG=<lang>``
##   probes one.  ``--lang`` takes every spelling ``ct record --lang`` takes.
## * ``--json`` or ``CODETRACER_JSON=on`` prints ONE JSON object on stdout and
##   nothing else (``DoctorReport.toJson``): ``{"schema": 1, "ready": ...,
##   "languages": [{"language", "ready", "checks": [{"category", "status",
##   "reason", "detail", "remedy"}]}]}``.  A check's ``status`` is ``pass``,
##   ``fail`` or ``skip``; every ``fail`` carries a ``reason`` and a
##   ``remedy``, every ``skip`` says in ``detail`` why it was not run.
## * A language is ready when none of its checks failed; the report is ready
##   when every listed language is, and the exit code follows it: 0 ready,
##   1 not ready, 2 for an argument error (unknown language, a malformed
##   ``CODETRACER_JSON``, a language given twice).
##
## ``ct doctor terminal`` is not a language: it is the terminal front-end's
## capability report, which ``launch.nim`` hands to ``codetracer-tui``.  The
## parser here only recognises it (``DoctorOptions.terminal``).
##
## ## Probe, do not infer
##
## A recorder counts as ready only after it was FOUND where ``ct record``
## looks for it and RUN in its version mode, answering with its version line
## (``codetracer-<name>-recorder <version>`` for the recorders that follow the
## CodeTracer recorder CLI convention, any line for the other tools) within
## ``DoctorProbeTimeoutMs`` -- 10 seconds.  A probe still running at the limit
## is stopped together with its process group and fails with reason
## ``timeout``; ``recorder_version_probe.runBounded`` is the runner.  Probes
## run one at a time and each distinct command runs at most once per report,
## so the native backends that a dozen languages share are asked once.
##
## Probes only read: they run version modes and look files up, and never
## install, configure or write anything.  That is why the native backend's
## location is read with ``findConfig`` / ``parseConfig`` and not with
## ``loadConfig``, which writes a default configuration when there is none.
##
## ## What ``ct record`` needs, per language
##
## The checks come from the same tables ``ct record`` dispatches on, so the
## doctor cannot claim a language ``ct record`` would refuse:
##
## * A language with a dedicated recorder (``recorder_dispatch``'s
##   ``recorderToolFor`` declares it): the language runtime the recorder runs
##   under, if it has one (``language-runtime``), the recorder itself
##   (``recorder-presence``) and the recorder's version mode
##   (``recorder-version``).  A recorder the runtime LOADS (PHP's extension)
##   has no version mode, so that check is a ``skip`` saying so.
## * Python additionally needs ``codetracer_python_recorder`` importable by
##   the interpreter ``ct record`` would use (the same resolution as
##   ``trace/record.nim``), and its version is asked of that module:
##   ``<python> -m codetracer_python_recorder --version``.
## * The native family (C, C++, Rust, Go, ...), which ``ct-native-replay``
##   records: ``ct-native-replay`` and the backend it uses by default for the
##   language on this host (``ct-mcr`` for MCR, ``rr`` where rr is the
##   default), as ``backend-reachability`` checks.
##
## ``host-capability`` and ``licensing`` checks are not produced yet; the
## categories exist in ``CheckCategory`` so the report's vocabulary is
## complete.

import std/[json, os, strutils, tables]
import ../common/[config, lang, paths]
import trace/[native_backend_selection, portable_route, recorder_dispatch,
              recorder_version_probe]

type
  CheckCategory* = enum
    ## What a check is about.  The string values are the report's
    ## ``category`` values.
    ccRecorderPresence = "recorder-presence"
    ccRecorderVersion = "recorder-version"
    ccLanguageRuntime = "language-runtime"
    ccHostCapability = "host-capability"
    ccBackendReachability = "backend-reachability"
    ccLicensing = "licensing"

  CheckStatus* = enum
    csPass = "pass"
    csFail = "fail"
    csSkip = "skip"   ## not run here; ``detail`` says why

  FailReason* = enum
    ## Why a check failed.  The string values are the report's ``reason``.
    frNone = ""                              ## the check did not fail
    frNotFound = "not-found"                 ## nothing where `ct` looks
    frTimeout = "timeout"                    ## no answer within the limit
    frBadVersionOutput = "bad-version-output"
      ## a recorder ran but did not answer with its version line (or exited
      ## non-zero, or was killed)
    frIncompatibleVersion = "incompatible-version"
    frMissingPrerequisite = "missing-prerequisite"
    frUnreachable = "unreachable"
      ## the program could not be run, or a backend did not answer
    frUnlicensed = "unlicensed"

  DoctorCheck* = object
    category*: CheckCategory
    status*: CheckStatus
    reason*: FailReason   ## ``frNone`` unless ``status == csFail``
    detail*: string       ## what was found or run, or why it was skipped
    remedy*: string       ## what to do about a failure; "" otherwise

  LanguageReport* = object
    language*: string     ## the report name (``DoctorTarget.name``)
    checks*: seq[DoctorCheck]

  DoctorReport* = object
    languages*: seq[LanguageReport]

  DoctorTarget* = object
    ## One entry of the report: a language, or a target ISA that ``--lang``
    ## names on its own.
    name*: string             ## lower case: ``python``, ``rust``, ``wasm``
    lang*: Lang               ## ``LangUnknown`` for an ISA-only target
    sel*: RecorderSelector    ## what ``ct record`` dispatches on

  DoctorOptions* = object
    ## The command line and its environment twins, resolved.
    error*: string            ## non-empty: an argument error (exit 2)
    terminal*: bool           ## ``ct doctor terminal``
    json*: bool
    targets*: seq[DoctorTarget]

  DoctorProbe* = object
    ## The time limit, and the answers of the commands already run for this
    ## report: each distinct command runs at most once.
    timeoutMs*: int
    runs: Table[string, BoundedRun]

const
  DoctorReportSchema* = 1
    ## The report's ``schema``.  It changes only when a field is removed or
    ## changes meaning; adding a field or a category value does not.
  DoctorProbeTimeoutMs* = 10_000
    ## The limit every probe runs under.
  LangEnvVar* = "CODETRACER_LANG"
  JsonEnvVar* = "CODETRACER_JSON"
  TerminalTopic* = "terminal"
  ExitReady* = 0
  ExitNotReady* = 1
  ExitUsage* = 2

  IsaTargets = [("wasm", tiWasm), ("polkavm", tiPolkaVm),
                ("solana", tiSolanaSbf)]
    ## The target ISAs ``ct record --lang`` names without a language
    ## (``common_lang.TargetIsaSpellings``), under the one name each is
    ## reported as.  Their recorders are properties of the ISA.

  PythonRecorderModule = "codetracer_python_recorder"
  PythonRecorderName = "codetracer-python-recorder"
  PythonModuleMissingStatus = 3
  PythonFindSpecScript =
    "import importlib.util, sys\n" &
    "sys.exit(0 if importlib.util.find_spec('" & PythonRecorderModule &
      "') is not None else " & $PythonModuleMissingStatus & ")\n"
    ## Looks the module up WITHOUT importing it (``find_spec`` of a
    ## top-level name runs none of its code), the read-only half of
    ## ``trace/record.nim``'s ``checkPythonRecorder``.
  PythonInterpreterHint =
    "point CodeTracer at an interpreter with " &
    "CODETRACER_PYTHON_INTERPRETER=/path/to/python"
  PythonInterpreterRemedy =
    "install Python 3 and put `python3` on PATH, or " & PythonInterpreterHint

# ---------------------------------------------------------------------------
# Targets and options
# ---------------------------------------------------------------------------

proc langTarget(lang: Lang): DoctorTarget =
  DoctorTarget(name: toCLang(lang), lang: lang, sel: selectorOfLang(lang))

proc isaTarget(name: string, isa: TargetIsa): DoctorTarget =
  DoctorTarget(name: name, lang: LangUnknown,
               sel: selector(slUnknown, isa, raVmEmulation))

proc knownTargets*(): seq[DoctorTarget] =
  ## Every entry of a full report, in a stable order: the languages
  ## ``ct record`` can record (``SUPPORTED_LANGS``, declaration order), then
  ## the ISA-only targets.
  for lang in SUPPORTED_LANGS:
    result.add(langTarget(lang))
  for (name, isa) in IsaTargets:
    result.add(isaTarget(name, isa))

proc knownTargetNames*(): seq[string] =
  ## The names ``--lang`` accepts as report names: every full-report entry
  ## and the languages ``ct record`` declares it cannot record (which a
  ## full report leaves out, but which can be asked about by name).
  for target in knownTargets():
    result.add(target.name)
  for lang in DeclaredUnsupportedLangs:
    result.add(toCLang(lang))

proc resolveTarget*(spelling: string; target: var DoctorTarget): bool =
  ## The entry ``spelling`` names: a report name (``python``, ``bash``,
  ## ``wasm``), or any spelling ``ct record --lang`` takes (``py``, ``rb``,
  ## ``js``, ``rust-wasm``, ``solanasbf``), case-insensitively.  false for
  ## anything else.
  let key = spelling.strip().toLowerAscii()
  if key.len == 0:
    return false
  # An ISA spelling first: `rust-wasm` is also a spelling of Rust, but what
  # `ct record --lang rust-wasm` records is the wasm target.
  let isa = targetIsaSpelling(key)
  if isa != tiUnknown:
    for (name, known) in IsaTargets:
      if known == isa:
        target = isaTarget(name, known)
        return true
  for known in knownTargets():
    if known.name == key:
      target = known
      return true
  for lang in DeclaredUnsupportedLangs:
    if toCLang(lang) == key:
      target = langTarget(lang)
      return true
  let lang = toLang(key)
  if lang != LangUnknown and
     (isSupportedLang(lang) or lang in DeclaredUnsupportedLangs):
    target = langTarget(lang)
    return true
  false

proc parseDoctorOptions*(positional, langFlag: string; jsonFlag: bool;
                         envLang, envJson: string): DoctorOptions =
  ## Resolve ``ct doctor [<topic-or-lang>] [--lang <lang>] [--json]`` against
  ## its environment twins, ``envLang`` (``CODETRACER_LANG``) and
  ## ``envJson`` (``CODETRACER_JSON``), each "" when unset.  PURE.
  ##
  ## A flag outranks its variable, and a variable is read only when its
  ## flag was not given.  ``--json`` is a switch, so ``CODETRACER_JSON=on``
  ## turns JSON on and ``off`` leaves it off; any other value is an argument
  ## error naming the variable.  The positional form ``ct doctor <lang>``
  ## is kept beside ``--lang`` (it was the only form before ``--lang``, and
  ## ``terminal`` is a topic that only it takes); giving the language both
  ## ways is an argument error rather than a silent choice.
  let positionalLang = positional.strip()
  let flagLang = langFlag.strip()
  if positionalLang.len > 0 and flagLang.len > 0:
    result.error = "the language was given twice (`" & positionalLang &
      "` and `--lang " & flagLang & "`); give it once"
    return

  result.json = jsonFlag
  if not jsonFlag and envJson.strip().len > 0:
    let (ok, on) = parseOnOff(envJson)
    if not ok:
      result.error = JsonEnvVar & " must be on or off (also 1/0, " &
        "true/false, yes/no), got '" & envJson & "'"
      return
    result.json = on

  let (requested, source) =
    if positionalLang.len > 0: (positionalLang, "")
    elif flagLang.len > 0: (flagLang, "--lang ")
    else: (envLang.strip(), LangEnvVar & "=")

  if requested.toLowerAscii() == TerminalTopic:
    if source.len > 0:
      result.error = "`" & TerminalTopic & "` is not a language (from `" &
        source & requested & "`); run `ct doctor " & TerminalTopic &
        "` for the terminal's capability report"
    elif result.json:
      result.error = "`ct doctor " & TerminalTopic & "` has no --json " &
        "report; `codetracer-tui --capabilities=json` prints the " &
        "terminal's report as JSON"
    else:
      result.terminal = true
    return

  if requested.len == 0:
    result.targets = knownTargets()
    return
  var target: DoctorTarget
  if not resolveTarget(requested, target):
    result.error = "unknown language `" & requested & "`" &
      (if source.len > 0: " (from `" & source & requested & "`)" else: "") &
      "; ct doctor knows " & knownTargetNames().join(", ") & ", and " &
      "every spelling `ct record --lang` takes"
    return
  result.targets = @[target]

proc doctorOptionsFromCli*(positional, langFlag: string;
                           jsonFlag: bool): DoctorOptions =
  ## ``parseDoctorOptions`` with the twins read from this process's
  ## environment.
  parseDoctorOptions(positional, langFlag, jsonFlag,
                     getEnv(LangEnvVar), getEnv(JsonEnvVar))

# ---------------------------------------------------------------------------
# Checks
# ---------------------------------------------------------------------------

func passCheck(category: CheckCategory, detail: string): DoctorCheck =
  DoctorCheck(category: category, status: csPass, detail: detail)

func skipCheck(category: CheckCategory, detail: string): DoctorCheck =
  DoctorCheck(category: category, status: csSkip, detail: detail)

func failCheck(category: CheckCategory, reason: FailReason,
               detail, remedy: string): DoctorCheck =
  DoctorCheck(category: category, status: csFail, reason: reason,
              detail: detail, remedy: remedy)

func ready*(language: LanguageReport): bool =
  ## None of the language's checks failed.
  for check in language.checks:
    if check.status == csFail:
      return false
  true

func ready*(report: DoctorReport): bool =
  ## Every listed language is ready.
  for language in report.languages:
    if not language.ready:
      return false
  true

proc initDoctorProbe*(timeoutMs = DoctorProbeTimeoutMs): DoctorProbe =
  DoctorProbe(timeoutMs: timeoutMs, runs: initTable[string, BoundedRun]())

proc run(probe: var DoctorProbe, argv: seq[string]): BoundedRun =
  ## ``argv`` under the probe's limit, once per report.
  let key = argv.join("\0")
  if key notin probe.runs:
    probe.runs[key] = runBounded(argv, probe.timeoutMs)
  probe.runs[key]

func limitText(timeoutMs: int): string =
  if timeoutMs mod 1000 == 0: $(timeoutMs div 1000) & " s"
  else: $timeoutMs & " ms"

func followsRecorderConvention*(label: string): bool =
  ## A ``codetracer-<name>-recorder`` answers ``--version`` with the line
  ## ``codetracer-<name>-recorder <version>``.  Other tools a language needs
  ## (``wazero``, ``nargo``, ``ct-mcr``) print versions of their own shape.
  label.startsWith("codetracer-") and label.endsWith("-recorder")

func versionLineIn*(output, label: string, conforming: bool): string =
  ## The version line of ``output``: for a ``conforming`` recorder the line
  ## ``<label> <version>`` (looked for on every line: a POSIX launch merges
  ## stderr, where a warning may come first), else the first non-empty line.
  ## "" when there is none.
  if not conforming:
    return firstNonEmptyLine(output)
  for line in output.splitLines():
    let text = line.strip()
    if text.startsWith(label & " ") and
       text[label.len + 1 .. ^1].strip().len > 0:
      return text
  ""

proc probeVersion*(probe: var DoctorProbe, category: CheckCategory,
                   argv: seq[string], label: string, conforming: bool,
                   remedy: string): DoctorCheck =
  ## Run ``argv`` -- a version mode -- under the probe's limit and judge the
  ## answer: ``pass`` with the version line as ``detail``, or ``fail`` with
  ## ``timeout`` (stopped at the limit), ``unreachable`` (could not be run;
  ## for a backend, also any answer that is not a version) or
  ## ``bad-version-output`` (ran, but no version line, or a non-zero exit).
  let shown = argv.join(" ")
  let answer = probe.run(argv)
  if not answer.started:
    return failCheck(category, frUnreachable,
      "`" & shown & "` could not be run: " & answer.error, remedy)
  if answer.timedOut:
    return failCheck(category, frTimeout,
      "`" & shown & "` did not answer within " & limitText(probe.timeoutMs) &
        " and was stopped", remedy)
  let line = versionLineIn(answer.output, label, conforming)
  if answer.exited and answer.exitCode == 0 and line.len > 0:
    return passCheck(category,
      if category == ccBackendReachability: argv[0] & ": " & line else: line)
  let what =
    if not answer.exited: "was killed by a signal"
    elif answer.exitCode != 0: "exited with status " & $answer.exitCode
    elif conforming: "did not print a `" & label & " <version>` line"
    else: "printed nothing"
  let printed = firstNonEmptyLine(answer.output)
  failCheck(category,
    if category == ccBackendReachability: frUnreachable else: frBadVersionOutput,
    "`" & shown & "` " & what &
      (if printed.len > 0: "; it printed: " & printed else: ""),
    remedy)

proc onDisk(path: string): string =
  ## ``path`` as it exists: an absolute path for an existing file, the
  ## ``PATH`` lookup of a bare name, "" when there is nothing.  The tool
  ## lookups take an override variable as given, so without this a stale
  ## override would read as installed.
  let candidate = path.strip()
  if candidate.len == 0:
    return ""
  if candidate.contains({'/', '\\'}):
    try:
      if fileExists(candidate):
        return absolutePath(candidate)
    except CatchableError:
      discard
    return ""
  findExe(candidate)

proc helpText(lines: openArray[string]): string =
  ## The ``help:`` lines of a ``ct record`` diagnostic as one remedy, so the
  ## doctor gives the advice ``ct record`` gives.
  var parts: seq[string]
  for line in lines:
    let text = line.strip()
    if text.startsWith("help:"):
      let help = text["help:".len .. ^1].strip()
      if help.len > 0:
        parts.add(help)
  parts.join(" ")

proc recorderRemedy(sel: RecorderSelector, artifact: RecorderArtifact): string =
  ## How to get ``artifact``, worded as ``ct record`` words it when the
  ## artifact is missing.
  var missing = artifact
  missing.path = ""
  helpText(missingRecorderMessage(sel, @[missing]))

proc versionArgv(sel: RecorderSelector, recorder, runtime: string): seq[string] =
  ## The command that asks the recorder ``ct record`` would run for its
  ## version, or nothing when the runtime it needs was not found.
  if sel.approach == raInstrumentedRuntime and sel.targetIsa == tiInterpreted and
     sel.language == slRuby:
    # `ct record` runs `ruby <recorder-script> ...`: the script is not run
    # on its own, so neither is its version mode.
    if runtime.len == 0:
      return @[]
    return @[runtime, recorder, "--version"]
  if sel.approach == raVmEmulation and sel.targetIsa == tiWasm:
    # `wazero` reports its version with a `version` subcommand.
    return @[recorder, "version"]
  @[recorder, "--version"]

proc declaredToolChecks(probe: var DoctorProbe,
                        sel: RecorderSelector): seq[DoctorCheck] =
  ## The checks of a recorder ``recorder_dispatch`` declares: its runtime,
  ## the recorder, and the recorder's version mode.
  let tool = recorderToolFor(sel)
  if not tool.supported:
    # Declared, but `ct record` has no recorder for it (Lua, GDScript).
    return @[failCheck(ccRecorderPresence, frNotFound, tool.recorderLabel,
                       helpText(missingRecorderMessage(sel, @[])))]
  var runtime = ""
  for artifact in recorderRequirements(sel):
    let found = if artifact.loaded: artifact.path else: onDisk(artifact.path)
    case artifact.kind
    of raRuntime:
      runtime = found
      if found.len > 0:
        result.add(passCheck(ccLanguageRuntime, found))
      else:
        result.add(failCheck(ccLanguageRuntime, frNotFound,
          "`" & artifact.label & "` was not found",
          recorderRemedy(sel, artifact)))
    of raRecorder:
      if found.len == 0:
        result.add(failCheck(ccRecorderPresence, frNotFound,
          "`" & artifact.label & "` was not found",
          recorderRemedy(sel, artifact)))
        result.add(skipCheck(ccRecorderVersion,
          "not run: `" & artifact.label & "` was not found"))
        continue
      result.add(passCheck(ccRecorderPresence, found))
      if artifact.loaded:
        result.add(skipCheck(ccRecorderVersion,
          "`" & found & "` is loaded by `" & tool.runtimeLabel &
            "`, not run, so it has no version mode to ask"))
        continue
      let argv = versionArgv(sel, found, runtime)
      if argv.len == 0:
        result.add(skipCheck(ccRecorderVersion,
          "not run: the recorder runs under `" & tool.runtimeLabel &
            "`, which was not found"))
        continue
      result.add(probe.probeVersion(ccRecorderVersion, argv, artifact.label,
        followsRecorderConvention(artifact.label),
        "check that `" & found & "` is a working " & artifact.label &
          "; to replace it: " & recorderRemedy(sel, artifact)))

proc stripEnclosingQuotes(value: string): string =
  if value.len >= 2:
    let first = value[0]
    let last = value[^1]
    if (first == '"' and last == '"') or (first == '\'' and last == '\''):
      return value[1..^2]
  value

proc resolveInterpreterCandidate(candidate: string): string =
  ## Mirrors ``trace/record.nim``: accept tilde-expansion, strip
  ## quoting, and validate the binary via ``findExe``.  Keep the
  ## helper local so ``doctor`` does not depend on the recorder
  ## module pulling in network / GUI imports.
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

proc resolvePythonInterpreterForDoctor(): tuple[path: string, error: string] =
  ## Same precedence as ``trace/record.nim``: explicit env override
  ## first, then ``python3`` / ``python`` / ``py`` on ``PATH``.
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
        return ("", envName & " is set to '" & value &
          "' but does not resolve to a Python interpreter")

  for binary in ["python3", "python", "py"]:
    let resolved = resolveInterpreterCandidate(binary)
    if resolved.len > 0:
      return (resolved, "")
  ("", "no Python interpreter was found (`python3`, `python` or `py` on " &
    "PATH, or CODETRACER_PYTHON_INTERPRETER)")

proc pythonModuleChecks(probe: var DoctorProbe): seq[DoctorCheck] =
  ## The interpreter ``ct record`` would use, the recorder module in it, and
  ## the module's version entry point.
  let (interpreter, resolverError) = resolvePythonInterpreterForDoctor()
  if interpreter.len == 0:
    return @[
      failCheck(ccLanguageRuntime, frNotFound, resolverError,
                PythonInterpreterRemedy),
      skipCheck(ccRecorderPresence, "not looked for: `" &
        PythonRecorderModule & "` is looked up in the interpreter, and " &
        "none was found"),
      skipCheck(ccRecorderVersion, "not run: no Python interpreter was found")]
  result.add(passCheck(ccLanguageRuntime, interpreter))
  let moduleCommand = interpreter & " -m " & PythonRecorderModule
  let installRemedy = "install it into that interpreter with `" &
    interpreter & " -m pip install " & PythonRecorderModule & "`, or " &
    PythonInterpreterHint & " that has it"
  let lookup = probe.run(@[interpreter, "-c", PythonFindSpecScript])
  if lookup.started and lookup.exited and not lookup.timedOut and
     lookup.exitCode == 0:
    result.add(passCheck(ccRecorderPresence, moduleCommand))
    result.add(probe.probeVersion(ccRecorderVersion,
      @[interpreter, "-m", PythonRecorderModule, "--version"],
      PythonRecorderName, conforming = true,
      "check that `" & moduleCommand & "` is a working " & PythonRecorderName &
        "; reinstall it with `" & interpreter & " -m pip install -U " &
        PythonRecorderModule & "`"))
    return
  if lookup.started and lookup.exited and not lookup.timedOut and
     lookup.exitCode == PythonModuleMissingStatus:
    result.add(failCheck(ccRecorderPresence, frNotFound,
      moduleCommand & ": no module named " & PythonRecorderModule,
      installRemedy))
  elif lookup.timedOut:
    result.add(failCheck(ccRecorderPresence, frTimeout,
      "`" & interpreter & "` did not look `" & PythonRecorderModule &
        "` up within " & limitText(probe.timeoutMs) & " and was stopped",
      "check that `" & interpreter & "` is a working Python interpreter, or " &
        PythonInterpreterRemedy))
  else:
    let printed = firstNonEmptyLine(lookup.output)
    let why =
      if not lookup.started: lookup.error
      elif not lookup.exited: "it was killed by a signal"
      elif printed.len > 0: "it exited with status " & $lookup.exitCode &
        ": " & printed
      else: "it exited with status " & $lookup.exitCode
    result.add(failCheck(ccRecorderPresence, frUnreachable,
      "`" & interpreter & "` could not look `" & PythonRecorderModule &
        "` up: " & why,
      "check that `" & interpreter & "` is a working Python interpreter, or " &
        PythonInterpreterRemedy))
  result.add(skipCheck(ccRecorderVersion,
    "not run: `" & PythonRecorderModule & "` is not available in " &
      interpreter))

proc nativeReplayLocation(): tuple[path, configFile: string] =
  ## Where ``ct record`` takes ``ct-native-replay`` from: the configuration's
  ## ``rrBackend.path``, else ``PATH`` (``config.loadConfig``'s order), read
  ## without writing anything.
  try:
    let file = findConfig(getCurrentDir(), configPath)
    if file.len > 0:
      let configured = parseConfig(readFile(file)).rrBackend.path
      if configured.len > 0:
        return (configured, file)
  except CatchableError:
    # An unreadable configuration is `ct record`'s to report; the PATH
    # lookup below is what it falls back to.
    discard
  (findExe("ct-native-replay"), "")

proc nativeBackendChecks(probe: var DoctorProbe,
                         target: DoctorTarget): seq[DoctorCheck] =
  ## ``ct-native-replay`` and the backend it records ``target`` with by
  ## default on this host.
  var guidanceParts: seq[string]
  for line in rrBackendMissingGuidanceLines():
    guidanceParts.add(line.strip())
  let guidance = guidanceParts.join(" ")
  let (configured, configFile) = nativeReplayLocation()
  let replay = onDisk(configured)
  if replay.len == 0:
    result.add(failCheck(ccBackendReachability, frNotFound,
      if configFile.len > 0:
        "ct-native-replay was not found at " & configured &
          " (rrBackend.path in " & configFile & ")"
      else: "ct-native-replay was not found on PATH",
      guidance))
  else:
    result.add(probe.probeVersion(ccBackendReachability,
      @[replay, "--version"], "ct-native-replay", conforming = false,
      "check that `" & replay & "` is a working ct-native-replay. " & guidance))

  case defaultNativeRecordingApproachFor(target.lang, hostRecordingPlatform())
  of raMcr:
    let mcrSel = selector(slNim, tiNative, raMcr)
    let mcrTool = recorderToolFor(mcrSel)
    let artifact = recorderArtifact(mcrTool, "")
    let mcr = onDisk(mcrRecorderExe())
    if mcr.len == 0:
      result.add(failCheck(ccBackendReachability, frNotFound,
        "ct-mcr, the MCR backend, was not found (CODETRACER_CT_MCR_CMD, " &
          "CODETRACER_CT_MCR_PATH, or `ct-mcr` / `ct_cli` on PATH)",
        recorderRemedy(mcrSel, artifact)))
    else:
      result.add(probe.probeVersion(ccBackendReachability,
        @[mcr, "--version"], "ct-mcr", conforming = false,
        "check that `" & mcr & "` is a working ct-mcr; to replace it: " &
          recorderRemedy(mcrSel, artifact)))
  of raRr:
    # `ct-native-replay` records with `$CT_RR_EXE`, else the `rr` beside it,
    # else the first `rr` on PATH.
    var rr = onDisk(getEnv("CT_RR_EXE"))
    if rr.len == 0 and replay.len > 0:
      rr = onDisk(replay.parentDir / "rr")
    if rr.len == 0:
      rr = findExe("rr")
    let rrRemedy = "install rr and put it on PATH, or set CT_RR_EXE=/path/to/rr"
    if rr.len == 0:
      result.add(failCheck(ccBackendReachability, frNotFound,
        "rr, the default backend for " & target.name & " here, was not " &
          "found (CT_RR_EXE, beside ct-native-replay, or on PATH)",
        rrRemedy))
    else:
      result.add(probe.probeVersion(ccBackendReachability,
        @[rr, "--version"], "rr", conforming = false,
        "check that `" & rr & "` is a working rr; or " & rrRemedy))
  else:
    discard

proc probeTarget*(probe: var DoctorProbe, target: DoctorTarget): LanguageReport =
  ## Every check of ``target``.
  result.language = target.name
  let tool = recorderToolFor(target.sel)
  if not tool.isDeclared:
    result.checks = probe.nativeBackendChecks(target)
    return
  if target.sel.language == slPython and
     target.sel.approach == raInstrumentedRuntime:
    result.checks = probe.pythonModuleChecks()
  # For Python these are the `codetracer-python-recorder` launcher that
  # `ct record` starts, after it has checked the module.
  result.checks.add(probe.declaredToolChecks(target.sel))

proc runDoctor*(targets: openArray[DoctorTarget],
                timeoutMs = DoctorProbeTimeoutMs): DoctorReport =
  ## The report for ``targets``, probed one at a time.
  var probe = initDoctorProbe(timeoutMs)
  for target in targets:
    result.languages.add(probe.probeTarget(target))

# ---------------------------------------------------------------------------
# Output
# ---------------------------------------------------------------------------

proc toJson*(check: DoctorCheck): JsonNode =
  result = %*{"category": $check.category, "status": $check.status}
  if check.status == csFail:
    result["reason"] = %($check.reason)
  if check.detail.len > 0:
    result["detail"] = %check.detail
  if check.status == csFail:
    result["remedy"] = %check.remedy

proc toJson*(report: DoctorReport): JsonNode =
  ## The report object, fields in a stable order.
  var languages = newJArray()
  for language in report.languages:
    var checks = newJArray()
    for check in language.checks:
      checks.add(check.toJson)
    languages.add(%*{"language": language.language,
                     "ready": language.ready, "checks": checks})
  %*{"schema": DoctorReportSchema, "ready": report.ready,
     "languages": languages}

proc renderText*(report: DoctorReport): string =
  ## The human report: one ``PASS``/``FAIL`` line per language (the keyword
  ## first, so it can be grepped), its checks under it, a ``help:`` line
  ## under each failure, and the verdict.
  result.add("ct doctor: recorder readiness check\n")
  result.add("-----------------------------------\n")
  var notReady = 0
  for language in report.languages:
    let verdict = if language.ready: "PASS" else: "FAIL"
    if not language.ready:
      inc notReady
    result.add("  " & verdict.alignLeft(5) & " " & language.language & "\n")
    for check in language.checks:
      var line = "        " & ($check.status).alignLeft(5) & " " &
        ($check.category).alignLeft(21)
      if check.status == csFail:
        line.add(" " & $check.reason & ":")
      if check.detail.len > 0:
        line.add(" " & check.detail)
      result.add(line & "\n")
      if check.status == csFail and check.remedy.len > 0:
        result.add("              help: " & check.remedy & "\n")
  result.add("\n")
  if notReady == 0:
    result.add("Result: PASS\n")
  else:
    result.add("Result: FAIL (" & $notReady & " of " &
      $report.languages.len & " not ready).\n")

proc doctorCommand*(options: DoctorOptions): int =
  ## Probe ``options.targets``, print the report (JSON or text) on stdout
  ## and return the exit code: ``ExitReady`` or ``ExitNotReady``.  The
  ## caller handles ``options.error`` (``ExitUsage``) and
  ## ``options.terminal`` before calling this.
  let report = runDoctor(options.targets)
  if options.json:
    stdout.write($report.toJson & "\n")
  else:
    stdout.write(report.renderText)
  flushFile(stdout)
  if report.ready: ExitReady else: ExitNotReady
