## doctor_json_report_test.nim
##
## `ct doctor` as a CI job sees it, through the real `ct` binary: the
## machine-readable report (`--json`, `CODETRACER_JSON`), the one-language
## option (`--lang <name>`, `CODETRACER_LANG`), the version-mode probe with its
## 10-second limit, and an exit code that follows the report's `ready`.
##
## The contract: `--json` prints ONE JSON object on stdout and nothing else, `{schema, ready, languages: [{language,
## ready, checks: [{category, status, reason?, detail?, remedy?}]}]}`; a
## language is ready when none of its checks failed and `ready` is true when
## every listed language is; a recorder is ready only if it was actually run in
## its version mode and answered with its `<binary> <version>` line within 10
## seconds; the exit code is 0 for ready, 1 for not ready and 2 for an argument
## error.
##
## Before this suite `ct doctor` probed Python only, took the language as a
## positional argument, had no `--json` and waited for its probe without a
## limit: `ct doctor --json` and `ct doctor --lang ruby` were refused by the
## argument parser, so a CI job had no report to gate on.
##
## ## How "installed" and "not installed" are arranged
##
## `ct` is run with `PATH` scrubbed to a scratch directory and with every
## recorder override cleared (the same arrangement as
## `record_missing_recorder_test.nim`, for the same reason: `paths.nim`
## resolves every recorder from its override and then from `PATH`, so a
## scrubbed environment IS a machine where nothing is installed).  A recorder
## is "installed" by putting a real `/bin/sh` script with its lookup name in
## that directory; the script answers `--version` the way the case needs.
##
## Mocking justification (workspace policy on mock objects): none.  The
## recorders are real executables `ct` really finds and runs; only their
## behaviour is chosen by the test.
##
## Compile and run (the `cli-record` lane does this for every file here):
##   nim c -r src/tests/cli/doctor_json_report_test.nim
## The binary is `$CODETRACER_E2E_CT_PATH`, else `$CODETRACER_BUILD_DIR/bin/ct`,
## else `src/build-debug-repro/bin/ct`, as in the other CLI suites.

when not defined(posix):
  {.fatal: "doctor_json_report_test drives /bin/sh recorders: POSIX only".}

import std/[json, os, osproc, posix, sets, strutils, times, unittest]

const
  ProbeLimitSeconds = 10.0
    ## The time limit every probe runs under.
  RunTimeoutSeconds = 120
    ## A watchdog for one `ct doctor` run, so a regression that waits without
    ## a limit fails this suite instead of wedging the lane.
  Categories = ["recorder-presence", "recorder-version", "language-runtime",
                "host-capability", "backend-reachability", "licensing"]
    ## The report's `category` values.
  Statuses = ["pass", "fail", "skip"]

  ClearedOverrides = [
    # Every override `paths.nim`, `recorder_dispatch.nim` and the doctor's
    # Python interpreter lookup consult, plus the two the doctor reads for
    # its own options.  Cleared so the child sees only what the case puts on
    # its PATH.
    "CODETRACER_LANG", "CODETRACER_JSON",
    "CODETRACER_PHP_EXE_PATH", "CODETRACER_PHP_RECORDER_EXTENSION",
    "CODETRACER_PHP_RECORDER_PATH",
    "CODETRACER_RUBY_EXE_PATH", "CODETRACER_RUBY_RECORDER_PATH",
    "CODETRACER_JS_RECORDER_PATH", "CODETRACER_PYTHON_RECORDER_PATH",
    "CODETRACER_BEAM_RECORDER_BIN", "CODETRACER_ELIXIR_RECORDER_BIN",
    "CODETRACER_ELIXIR_EXE_PATH", "CODETRACER_ESCRIPT_EXE_PATH",
    "CODETRACER_PYTHON_INTERPRETER", "PYTHON_EXECUTABLE", "PYTHONEXECUTABLE",
    "PYTHON", "CODETRACER_PYTHON_EXE_PATH",
    "CODETRACER_NOIR_EXE_PATH", "CODETRACER_WASM_VM_PATH",
    "CODETRACER_NIM_EXE_PATH",
    "CODETRACER_CT_MCR_CMD", "CODETRACER_CT_MCR_PATH",
    "CODETRACER_NATIVE_SERVER_RECORDER_PATH",
    "CODETRACER_CAIRO_RECORDER_PATH", "CODETRACER_MIDEN_RECORDER_PATH",
    "CODETRACER_MOVE_RECORDER_PATH", "CODETRACER_SOLANA_RECORDER_PATH",
    "CODETRACER_FUEL_RECORDER_PATH", "CODETRACER_CIRCOM_RECORDER_PATH",
    "CODETRACER_LEO_RECORDER_PATH", "CODETRACER_POLKAVM_RECORDER_PATH",
    "CODETRACER_TON_RECORDER_PATH", "CODETRACER_CARDANO_RECORDER_PATH",
    "CODETRACER_FLOW_RECORDER_PATH", "CODETRACER_EVM_RECORDER_PATH",
  ]

type
  DoctorRun = object
    exitCode: int
    stdout: string
    stderr: string
    seconds: float

proc repoRoot(): string =
  ## ``<repo>/src/tests/cli`` -> ``<repo>``
  currentSourcePath.parentDir.parentDir.parentDir.parentDir

proc ctBinary(): string =
  ## The binary the other CLI suites drive (``record_missing_recorder_test``).
  result = getEnv("CODETRACER_E2E_CT_PATH", "")
  if result.len > 0:
    return
  let buildDir = getEnv("CODETRACER_BUILD_DIR",
                        repoRoot() / "src" / "build-debug-repro")
  result = buildDir / "bin" / "ct"

proc scratchDir(name: string): string =
  ## A fresh directory for one case, with the empty ``bin`` directory that
  ## is the case's whole ``PATH``.  It is also the case's working
  ## directory, so no `.config.yaml` of the checkout is found by walking up.
  result = getTempDir() / "ct-doctor-json-report-test" / name
  removeDir(result)
  createDir(result / "bin")

proc writeRecorder(dir, name, body: string): string =
  ## An executable ``/bin/sh`` script ``dir/name``.  Only absolute paths may
  ## be used in ``body``: the case's PATH holds nothing but ``dir``.
  result = dir / name
  writeFile(result, "#!/bin/sh\n" & body)
  setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec})

proc answeringRecorder(dir, name, versionLine: string): string =
  ## A recorder whose version mode prints ``versionLine`` and exits 0, and
  ## which refuses everything else: `ct doctor` must never record.
  writeRecorder(dir, name,
    "if [ \"$1\" = \"--version\" ]; then echo " & quoteShell(versionLine) &
      "; exit 0; fi\n" &
    "echo \"unexpected arguments: $*\" >&2\nexit 64\n")

proc runDoctor(scratch: string; args: seq[string];
               setVars: seq[(string, string)] = @[]): DoctorRun =
  ## Run ``ct <args>`` with ``PATH`` scrubbed to ``scratch / "bin"`` and the
  ## recorder overrides cleared, in ``scratch``.  stdout and stderr are kept
  ## APART (redirected to files by the shell): "prints one JSON object on
  ## stdout and nothing else" is a claim about stdout alone.
  ##
  ## `env -i` is not used, as in `record_missing_recorder_test`: `ct` needs
  ## HOME and the loader variables its build was linked with.  The scrubbed
  ## PATH is given to `ct` by `env`, so the shell keeps its own PATH for
  ## `timeout`.  ``setVars`` is applied after the overrides are cleared.
  let binDir = scratch / "bin"
  createDir(binDir)
  let outFile = scratch / "stdout.txt"
  let errFile = scratch / "stderr.txt"
  var cmd = "cd " & quoteShell(scratch) & " && timeout " &
    $RunTimeoutSeconds & " env"
  for name in ClearedOverrides:
    cmd.add(" -u " & name)
  # A PHP extension at the installed-package location would otherwise depend
  # on where the binary under test lives.
  cmd.add(" CODETRACER_PHP_RECORDER_EXTENSION=" &
    quoteShell(scratch / "no-such-extension.so"))
  for (name, value) in setVars:
    cmd.add(" " & name & "=" & quoteShell(value))
  cmd.add(" PATH=" & quoteShell(binDir))
  cmd.add(" " & quoteShell(ctBinary()))
  for arg in args:
    cmd.add(" " & quoteShell(arg))
  cmd.add(" >" & quoteShell(outFile) & " 2>" & quoteShell(errFile))
  let started = epochTime()
  let (_, code) = execCmdEx(cmd)
  result.seconds = epochTime() - started
  result.exitCode = code
  result.stdout = if fileExists(outFile): readFile(outFile) else: ""
  result.stderr = if fileExists(errFile): readFile(errFile) else: ""

proc describe(run: DoctorRun): string =
  ## What a failed check prints, so a red run says what `ct` actually did.
  "exit " & $run.exitCode & " after " & formatFloat(run.seconds, ffDecimal, 1) &
    " s\n--- stdout\n" & run.stdout & "\n--- stderr\n" & run.stderr

proc isKebabCase(s: string): bool =
  ## ``not-found``, ``bad-version-output``: lower-case words joined by ``-``.
  if s.len == 0 or s[0] == '-' or s[^1] == '-' or "--" in s:
    return false
  for ch in s:
    if ch notin {'a'..'z', '-'}:
      return false
  true

proc parseReport(run: DoctorRun): JsonNode =
  ## The report, or a failed check naming what was printed instead.  The
  ## WHOLE of stdout must be one JSON object.
  try:
    result = parseJson(run.stdout)
  except CatchableError as e:
    checkpoint "stdout is not one JSON object (" & e.msg & ")\n" & describe(run)
    fail()
    return newJObject()
  if result.kind != JObject:
    checkpoint "stdout is JSON but not an object\n" & describe(run)
    fail()
    return newJObject()

proc isKind(node: JsonNode; key: string; kind: JsonNodeKind): bool =
  ## ``node[key]`` exists and is of ``kind``.  ``{}`` is nil-safe, so this
  ## holds for a nil ``node`` too (and is false).
  let value = node{key}
  value != nil and value.kind == kind

proc entries(node: JsonNode; key: string): seq[JsonNode] =
  ## The array ``node[key]``, or nothing when it is missing or not an array:
  ## a report of the wrong shape must fail this suite's checks, not crash it.
  if node.isKind(key, JArray):
    for item in node[key]:
      result.add item

proc checkReportShape(report: JsonNode) =
  ## Every rule of the report's shape that holds on any host:
  ## field kinds, the closed `category` and `status` sets, a `reason` and a
  ## `remedy` on every failure, a `detail` on every skip, and both `ready`
  ## values derived from the checks.
  check report{"schema"}.getInt(-1) == 1
  check report.isKind("ready", JBool)
  check report.isKind("languages", JArray)
  check report.entries("languages").len > 0
  var names = initHashSet[string]()
  var allReady = true
  for lang in report.entries("languages"):
    let name = lang{"language"}.getStr()
    checkpoint "language " & name
    check name.len > 0
    check name == name.toLowerAscii
    check name notin names
    names.incl name
    check lang.isKind("ready", JBool)
    check lang.isKind("checks", JArray)
    check lang.entries("checks").len > 0
    var anyFailed = false
    for c in lang.entries("checks"):
      let category = c{"category"}.getStr()
      let status = c{"status"}.getStr()
      checkpoint "  check " & $c
      check category in Categories
      check status in Statuses
      case status
      of "fail":
        anyFailed = true
        check isKebabCase(c{"reason"}.getStr())
        check c{"remedy"}.getStr().strip().len > 0
      of "skip":
        check c{"detail"}.getStr().strip().len > 0
      else:
        check c{"reason"} == nil
    check lang{"ready"}.getBool(anyFailed) == not anyFailed
    if anyFailed:
      allReady = false
  check report{"ready"}.getBool(not allReady) == allReady

proc language(report: JsonNode; name: string): JsonNode =
  ## The entry for ``name``, or nil (every accessor used on it is nil-safe).
  for lang in report.entries("languages"):
    if lang{"language"}.getStr() == name:
      return lang
  nil

proc checksOf(lang: JsonNode; category: string): seq[JsonNode] =
  for c in lang.entries("checks"):
    if c{"category"}.getStr() == category:
      result.add c

proc languageNames(report: JsonNode): seq[string] =
  for lang in report.entries("languages"):
    result.add lang{"language"}.getStr()

proc alive(pid: int): bool =
  ## ``kill(pid, 0)`` succeeds while ``pid`` exists.
  pid > 0 and posix.kill(Pid(pid), 0) == 0

suite "ct doctor --json: the report a CI job gates on":

  test "nothing installed: one JSON object on stdout, every language not ready, exit 1":
    let scratch = scratchDir("nothing-installed")
    let run = runDoctor(scratch, @["doctor", "--json"])
    checkpoint describe(run)
    let report = parseReport(run)
    checkReportShape(report)
    check report{"ready"}.getBool(true) == false
    check run.exitCode == 1
    # Every recorder language `ct record` can record, not Python alone.
    let names = languageNames(report)
    for expected in ["python", "ruby", "javascript", "bash", "zsh", "wasm"]:
      checkpoint "expected language " & expected & " in " & $names
      check expected in names
    # Nothing is installed, so no language is ready and each one says what
    # was not found.
    for lang in report.entries("languages"):
      checkpoint "language " & lang{"language"}.getStr()
      check lang{"ready"}.getBool(true) == false
      var notFound = false
      for c in lang.entries("checks"):
        if c{"status"}.getStr() == "fail" and c{"reason"}.getStr() == "not-found":
          notFound = true
      check notFound
    # A native language is recorded through the native backends, so its
    # entry reports their reachability: `ct-native-replay` and `ct-mcr`.
    let rust = report.language("rust")
    check not rust.isNil  # (a failed `!= nil` check would print the nil node)
    var backendDetails = ""
    for c in rust.checksOf("backend-reachability"):
      backendDetails.add c{"detail"}.getStr() & "\n"
    check "ct-native-replay" in backendDetails
    check "ct-mcr" in backendDetails
    # Python's runtime is the interpreter `ct record` would use: none here.
    let python = report.language("python")
    check not python.isNil
    let runtime = python.checksOf("language-runtime")
    check runtime.len == 1
    if runtime.len == 1:
      check runtime[0]{"status"}.getStr() == "fail"
      check runtime[0]{"reason"}.getStr() == "not-found"
      check "CODETRACER_PYTHON_INTERPRETER" in runtime[0]{"remedy"}.getStr()

  test "--lang <name>: a recorder that answers its version mode is ready, exit 0":
    let scratch = scratchDir("bash-ready")
    discard answeringRecorder(scratch / "bin", "codetracer-bash-recorder",
                              "codetracer-bash-recorder 9.9.9")
    let run = runDoctor(scratch, @["doctor", "--json", "--lang", "bash"])
    checkpoint describe(run)
    let report = parseReport(run)
    checkReportShape(report)
    check languageNames(report) == @["bash"]
    check report{"ready"}.getBool(false) == true
    check run.exitCode == 0
    let bash = report.language("bash")
    let presence = bash.checksOf("recorder-presence")
    check presence.len == 1
    if presence.len == 1:
      check presence[0]{"status"}.getStr() == "pass"
      check (scratch / "bin" / "codetracer-bash-recorder") in
        presence[0]{"detail"}.getStr()
    let version = bash.checksOf("recorder-version")
    check version.len == 1
    if version.len == 1:
      check version[0]{"status"}.getStr() == "pass"
      check "codetracer-bash-recorder 9.9.9" in version[0]{"detail"}.getStr()

  test "partial readiness is reported per language and the exit code follows the top-level ready":
    let scratch = scratchDir("partial")
    discard answeringRecorder(scratch / "bin", "codetracer-bash-recorder",
                              "codetracer-bash-recorder 9.9.9")
    let run = runDoctor(scratch, @["doctor", "--json"])
    checkpoint describe(run)
    let report = parseReport(run)
    checkReportShape(report)
    check report.language("bash"){"ready"}.getBool(false) == true
    check report.language("zsh"){"ready"}.getBool(true) == false
    check report{"ready"}.getBool(true) == false
    check run.exitCode == 1

  test "a version mode that does not answer within 10 s fails with reason timeout and is stopped":
    let scratch = scratchDir("timeout")
    let sleepExe = findExe("sleep", followSymlinks = false)
    require sleepExe.len > 0
    let pidFile = scratch / "recorder.pid"
    discard writeRecorder(scratch / "bin", "codetracer-zsh-recorder",
      "echo $$ > " & quoteShell(pidFile) & "\n" &
      "exec " & quoteShell(sleepExe) & " 60\n")
    let run = runDoctor(scratch, @["doctor", "--json", "--lang", "zsh"])
    checkpoint describe(run)
    let report = parseReport(run)
    checkReportShape(report)
    let version = report.language("zsh").checksOf("recorder-version")
    check version.len == 1
    if version.len == 1:
      check version[0]{"status"}.getStr() == "fail"
      check version[0]{"reason"}.getStr() == "timeout"
    check report{"ready"}.getBool(true) == false
    check run.exitCode == 1
    # The limit is 10 s, and it is a bound: the run neither gave up early
    # nor waited for the recorder's 60 s.
    check run.seconds >= ProbeLimitSeconds - 0.5
    check run.seconds < ProbeLimitSeconds + 15.0
    # A probe still running at the limit is stopped, not left behind.  It is
    # reaped once killed, so give that a moment before calling it a survivor.
    check fileExists(pidFile)
    if fileExists(pidFile):
      let pid = parseInt(readFile(pidFile).strip())
      let deadline = epochTime() + 3.0
      while alive(pid) and epochTime() < deadline:
        sleep(50)
      let survived = alive(pid)
      if survived:
        discard posix.kill(Pid(pid), SIGKILL)   # do not leave it behind
      check not survived

  test "a version mode that prints something else than `<binary> <version>` fails with bad-version-output":
    let scratch = scratchDir("bad-version")
    discard writeRecorder(scratch / "bin", "codetracer-js-recorder",
      "echo 'usage: recorder [options] program'\nexit 0\n")
    let run = runDoctor(scratch, @["doctor", "--json", "--lang", "javascript"])
    checkpoint describe(run)
    let report = parseReport(run)
    checkReportShape(report)
    let version = report.language("javascript").checksOf("recorder-version")
    check version.len == 1
    if version.len == 1:
      check version[0]{"status"}.getStr() == "fail"
      check version[0]{"reason"}.getStr() == "bad-version-output"
    check run.exitCode == 1

suite "ct doctor options: --lang / CODETRACER_LANG, --json / CODETRACER_JSON":

  test "--lang takes the spellings `ct record --lang` takes":
    let scratch = scratchDir("lang-alias")
    let run = runDoctor(scratch, @["doctor", "--json", "--lang", "py"])
    checkpoint describe(run)
    let report = parseReport(run)
    checkReportShape(report)
    check languageNames(report) == @["python"]
    check run.exitCode == 1

  test "an unknown --lang is an argument error: exit 2, named on stderr, no report":
    let scratch = scratchDir("lang-unknown")
    let run = runDoctor(scratch, @["doctor", "--json", "--lang", "cobol"])
    checkpoint describe(run)
    check run.exitCode == 2
    check "cobol" in run.stderr
    check run.stdout.strip().len == 0

  test "CODETRACER_JSON and CODETRACER_LANG are the options' environment twins":
    let scratch = scratchDir("env-twins")
    discard answeringRecorder(scratch / "bin", "codetracer-bash-recorder",
                              "codetracer-bash-recorder 9.9.9")
    let run = runDoctor(scratch, @["doctor"],
      @[("CODETRACER_JSON", "on"), ("CODETRACER_LANG", "bash")])
    checkpoint describe(run)
    let report = parseReport(run)
    checkReportShape(report)
    check languageNames(report) == @["bash"]
    check run.exitCode == 0

  test "the flag wins over its environment twin":
    let scratch = scratchDir("flag-wins")
    discard answeringRecorder(scratch / "bin", "codetracer-bash-recorder",
                              "codetracer-bash-recorder 9.9.9")
    let run = runDoctor(scratch, @["doctor", "--json", "--lang", "bash"],
      @[("CODETRACER_JSON", "off"), ("CODETRACER_LANG", "ruby")])
    checkpoint describe(run)
    let report = parseReport(run)
    checkReportShape(report)
    check languageNames(report) == @["bash"]
    check run.exitCode == 0

  test "a CODETRACER_JSON that is not on/off is an argument error: exit 2":
    let scratch = scratchDir("json-env-bogus")
    let run = runDoctor(scratch, @["doctor"], @[("CODETRACER_JSON", "maybe")])
    checkpoint describe(run)
    check run.exitCode == 2
    check "CODETRACER_JSON" in run.stderr

  test "without --json the report is text, and the exit code still follows readiness":
    let scratch = scratchDir("text")
    discard answeringRecorder(scratch / "bin", "codetracer-bash-recorder",
                              "codetracer-bash-recorder 9.9.9")
    let ready = runDoctor(scratch, @["doctor", "--lang", "bash"])
    checkpoint describe(ready)
    check ready.exitCode == 0
    check "PASS" in ready.stdout
    check "bash" in ready.stdout
    expect JsonParsingError:
      discard parseJson(ready.stdout)
    let notReady = runDoctor(scratch, @["doctor", "--lang", "zsh"])
    checkpoint describe(notReady)
    check notReady.exitCode == 1
    check "FAIL" in notReady.stdout
