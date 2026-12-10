## Unit tests for ``doctor.nim``: the parts of ``ct doctor`` that can be
## asserted without a ``ct`` binary -- option resolution against the
## environment twins, the language names ``--lang`` accepts, the report's
## readiness and JSON shape, and how a version-mode answer is judged
## (through real ``/bin/sh`` programs, under a short limit).
##
## The end-to-end contract, through the real binary with recorders put on a
## scrubbed ``PATH``, is ``src/tests/cli/doctor_json_report_test.nim``.
##
## Mocking justification (workspace policy on mock objects): none.  The
## programs ``probeVersion`` runs are real executables.
##
## Compile and run:
##   nim c -r --mm:refc src/ct/doctor_test.nim

when not defined(posix):
  {.fatal: "doctor_test drives /bin/sh scripts: POSIX only".}

import std/[json, os, posix, sets, strutils, times, unittest]
import doctor

proc scratchDir(name: string): string =
  result = getTempDir() / "ct-doctor-test" / name
  removeDir(result)
  createDir(result)

proc writeScript(dir, name, body: string): string =
  ## An executable ``/bin/sh`` script ``dir/name`` with ``body``.
  result = dir / name
  writeFile(result, "#!/bin/sh\n" & body)
  setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec})

proc names(options: DoctorOptions): seq[string] =
  for target in options.targets:
    result.add(target.name)

proc resolved(spelling: string): string =
  ## The report name ``spelling`` resolves to, or "" when it names nothing.
  var target: DoctorTarget
  if resolveTarget(spelling, target): target.name else: ""

suite "ct doctor options: positional, --lang, CODETRACER_LANG, --json, CODETRACER_JSON":

  test "no language anywhere probes every known language":
    let options = parseDoctorOptions("", "", false, "", "")
    check options.error == ""
    check not options.terminal
    check not options.json
    check options.names == (block:
      var all: seq[string]
      for target in knownTargets(): all.add(target.name)
      all)

  test "the positional form and --lang name one language":
    check parseDoctorOptions("python", "", false, "", "").names == @["python"]
    check parseDoctorOptions("", "python", false, "", "").names == @["python"]

  test "the flag outranks CODETRACER_LANG, which is read only without one":
    check parseDoctorOptions("", "bash", false, "ruby", "").names == @["bash"]
    check parseDoctorOptions("zsh", "", false, "ruby", "").names == @["zsh"]
    check parseDoctorOptions("", "", false, "ruby", "").names == @["ruby"]

  test "the language given both ways is an argument error":
    let options = parseDoctorOptions("bash", "zsh", false, "", "")
    check options.error.len > 0
    check options.targets.len == 0

  test "an unknown language is an argument error that names it and its source":
    let fromFlag = parseDoctorOptions("", "cobol", false, "", "")
    check "cobol" in fromFlag.error
    check "--lang" in fromFlag.error
    let fromEnv = parseDoctorOptions("", "", false, "cobol", "")
    check "cobol" in fromEnv.error
    check LangEnvVar in fromEnv.error

  test "CODETRACER_JSON takes on/off and its spellings; the flag outranks it":
    for on in ["on", "ON", "1", "true", "yes"]:
      checkpoint on
      check parseDoctorOptions("", "", false, "", on).json
    for off in ["off", "0", "false", "no"]:
      checkpoint off
      let options = parseDoctorOptions("", "", false, "", off)
      check options.error == ""
      check not options.json
    check parseDoctorOptions("", "", true, "", "off").json

  test "a CODETRACER_JSON that is not on/off is an argument error naming it":
    let options = parseDoctorOptions("", "", false, "", "maybe")
    check JsonEnvVar in options.error
    check "maybe" in options.error

  test "`terminal` is a topic of the positional form only, and has no --json":
    let topic = parseDoctorOptions("terminal", "", false, "", "")
    check topic.error == ""
    check topic.terminal
    check parseDoctorOptions("TERMINAL", "", false, "python", "").terminal
    check parseDoctorOptions("", "terminal", false, "", "").error.len > 0
    check parseDoctorOptions("", "", false, "terminal", "").error.len > 0
    check parseDoctorOptions("terminal", "", true, "", "").error.len > 0

suite "ct doctor languages":

  test "a full report lists every recorder language and ISA target once":
    var seen = initHashSet[string]()
    for target in knownTargets():
      checkpoint target.name
      check target.name.len > 0
      check target.name == target.name.toLowerAscii
      check target.name notin seen
      seen.incl target.name
    for expected in ["python", "ruby", "javascript", "php", "bash", "zsh",
                     "elixir", "erlang", "noir", "nim", "c", "cpp", "rust",
                     "go", "solidity", "wasm", "polkavm", "solana"]:
      checkpoint expected
      check expected in seen
    # Lua and GDScript have no recorder `ct record` can run: a full report
    # leaves them out, and asking for them by name reports why.
    check "lua" notin seen
    check "gdscript" notin seen

  test "--lang takes the report names and every `ct record --lang` spelling":
    check resolved("python") == "python"
    check resolved("py") == "python"
    check resolved("Python") == "python"
    check resolved("rb") == "ruby"
    check resolved("js") == "javascript"
    check resolved("bash") == "bash"
    check resolved("wasm") == "wasm"
    check resolved("rust-wasm") == "wasm"
    check resolved("solanasbf") == "solana"
    check resolved("polkavm") == "polkavm"
    check resolved("lua") == "lua"
    check resolved("cobol") == ""
    check resolved("") == ""
    check resolved("terminal") == ""

  test "a language ct record declares it cannot record fails with a remedy":
    var target: DoctorTarget
    require resolveTarget("lua", target)
    let report = runDoctor([target], timeoutMs = 2_000)
    require report.languages.len == 1
    check not report.languages[0].ready
    check report.languages[0].checks.len == 1
    let check0 = report.languages[0].checks[0]
    check check0.status == csFail
    check check0.reason == frNotFound
    check check0.remedy.len > 0

suite "ct doctor report":

  test "readiness: a language is ready without failures, the report when every language is":
    let ok = LanguageReport(language: "a", checks: @[
      DoctorCheck(category: ccRecorderPresence, status: csPass, detail: "/x"),
      DoctorCheck(category: ccRecorderVersion, status: csSkip, detail: "why")])
    let bad = LanguageReport(language: "b", checks: @[
      DoctorCheck(category: ccRecorderPresence, status: csFail,
                  reason: frNotFound, detail: "b", remedy: "install b")])
    check ok.ready
    check not bad.ready
    check DoctorReport(languages: @[ok]).ready
    check not DoctorReport(languages: @[ok, bad]).ready

  test "the JSON object carries schema, ready, and per-check fields by status":
    let report = DoctorReport(languages: @[
      LanguageReport(language: "a", checks: @[
        DoctorCheck(category: ccRecorderPresence, status: csPass, detail: "/x"),
        DoctorCheck(category: ccRecorderVersion, status: csFail,
                    reason: frTimeout, detail: "slow", remedy: "fix it"),
        DoctorCheck(category: ccLanguageRuntime, status: csSkip,
                    detail: "not here")])])
    let node = parseJson($report.toJson)
    check node["schema"].getInt == DoctorReportSchema
    check node["ready"].getBool == false
    let language = node["languages"][0]
    check language["language"].getStr == "a"
    check language["ready"].getBool == false
    let checks = language["checks"]
    check checks[0]["category"].getStr == "recorder-presence"
    check checks[0]["status"].getStr == "pass"
    check not checks[0].hasKey("reason")
    check not checks[0].hasKey("remedy")
    check checks[1]["status"].getStr == "fail"
    check checks[1]["reason"].getStr == "timeout"
    check checks[1]["remedy"].getStr == "fix it"
    check checks[2]["status"].getStr == "skip"
    check checks[2]["detail"].getStr == "not here"

  test "the text report puts the keyword first and ends with the verdict":
    let report = DoctorReport(languages: @[
      LanguageReport(language: "python", checks: @[
        DoctorCheck(category: ccRecorderPresence, status: csFail,
                    reason: frNotFound, detail: "gone", remedy: "install it")])])
    let text = report.renderText
    check "  FAIL  python" in text
    check "help: install it" in text
    check "Result: FAIL" in text

suite "ct doctor version probe":

  test "a recorder that follows the convention must print `<name> <version>`":
    check followsRecorderConvention("codetracer-bash-recorder")
    check not followsRecorderConvention("wazero")
    check versionLineIn("warning: x\ncodetracer-x-recorder 1.2\n",
                        "codetracer-x-recorder", true) == "codetracer-x-recorder 1.2"
    check versionLineIn("codetracer-x-recorder\n", "codetracer-x-recorder", true) == ""
    check versionLineIn("usage: x\n", "codetracer-x-recorder", true) == ""
    check versionLineIn("\n v1.2.3 \n", "wazero", false) == "v1.2.3"

  test "an answer within the limit passes with the version line as detail":
    let dir = scratchDir("answers")
    let exe = writeScript(dir, "codetracer-x-recorder",
      "echo 'codetracer-x-recorder 1.2.3'\n")
    var probe = initDoctorProbe(5_000)
    let result = probe.probeVersion(ccRecorderVersion, @[exe, "--version"],
      "codetracer-x-recorder", true, "remedy")
    check result.status == csPass
    check result.detail == "codetracer-x-recorder 1.2.3"

  test "no answer within the limit fails with reason timeout, stopped at the limit":
    let sleepExe = findExe("sleep", followSymlinks = false)
    require sleepExe.len > 0
    let dir = scratchDir("timeout")
    let pidFile = dir / "pid"
    let exe = writeScript(dir, "codetracer-x-recorder",
      "echo $$ > " & quoteShell(pidFile) & "\nexec " & quoteShell(sleepExe) &
        " 30\n")
    var probe = initDoctorProbe(1_000)
    let started = epochTime()
    let result = probe.probeVersion(ccRecorderVersion, @[exe, "--version"],
      "codetracer-x-recorder", true, "remedy")
    let elapsed = epochTime() - started
    checkpoint("returned after " & formatFloat(elapsed, ffDecimal, 2) & " s")
    check result.status == csFail
    check result.reason == frTimeout
    check result.remedy == "remedy"
    check elapsed < 1.0 + 4.0
    require fileExists(pidFile)
    let pid = Pid(parseInt(readFile(pidFile).strip()))
    let deadline = epochTime() + 3.0
    while posix.kill(pid, 0) == 0 and epochTime() < deadline:
      sleep(50)
    let survived = posix.kill(pid, 0) == 0
    if survived:
      discard posix.kill(pid, SIGKILL)
    check not survived

  test "a wrong line, a non-zero exit or a program that cannot run each fail by name":
    let dir = scratchDir("bad")
    var probe = initDoctorProbe(5_000)
    let usage = writeScript(dir, "usage", "echo 'usage: x'\n")
    let wrong = probe.probeVersion(ccRecorderVersion, @[usage, "--version"],
      "codetracer-x-recorder", true, "remedy")
    check wrong.status == csFail
    check wrong.reason == frBadVersionOutput
    check "usage: x" in wrong.detail
    let failing = writeScript(dir, "failing",
      "echo 'codetracer-x-recorder 1.0'\nexit 2\n")
    let nonZero = probe.probeVersion(ccRecorderVersion, @[failing, "--version"],
      "codetracer-x-recorder", true, "remedy")
    check nonZero.status == csFail
    check nonZero.reason == frBadVersionOutput
    check "status 2" in nonZero.detail
    let backend = probe.probeVersion(ccBackendReachability,
      @[failing, "--version"], "ct-x", false, "remedy")
    check backend.status == csFail
    check backend.reason == frUnreachable
    let missing = probe.probeVersion(ccRecorderVersion,
      @[dir / "absent", "--version"], "codetracer-x-recorder", true, "remedy")
    check missing.status == csFail
    check missing.reason == frUnreachable

  test "a command is run once per report, however many languages share it":
    let dir = scratchDir("once")
    let counter = dir / "runs"
    let exe = writeScript(dir, "ct-x",
      "echo run >> " & quoteShell(counter) & "\necho 'ct-x 1'\n")
    var probe = initDoctorProbe(5_000)
    for _ in 0 ..< 3:
      check probe.probeVersion(ccBackendReachability, @[exe, "--version"],
        "ct-x", false, "remedy").status == csPass
    check readFile(counter).splitLines().len - 1 == 1
