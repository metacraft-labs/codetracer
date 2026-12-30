## record_missing_recorder_test.nim
##
## What `ct record` does when the recorder for the detected language is not
## installed — asserted through the real `ct` binary, at the level a user hits.
##
## The Python path already modelled the right behaviour: it probes the
## interpreter (now `src/ct/trace/python_recorder.nim`) and, when the module is
## absent, says how to install it and exits non-zero.  No other language had
## anything.  Ruby, JavaScript, bash, zsh and the twelve blockchain recorders
## resolved their binary out of `paths.nim` and spawned it without checking
## the lookup had succeeded — with nothing on PATH the exe was the empty
## string, `startProcess` raised, `db_backend_record`'s `except CatchableError`
## swallowed the exception, and `ct` registered a trace for a recording that
## never ran.  PHP, Elixir and Erlang had no dispatch arm at all and produced
## `ERROR: unsupported trace kind db` **with exit status 0**.
##
## So this test asserts the three things that were each independently broken:
##
## 1. the exit code is non-zero — a script or CI job that checks `$?` must see
##    the failure;
## 2. the message names the LANGUAGE, so the user knows which of their files
##    could not be recorded;
## 3. the message names the REMEDY — the sibling repo that builds the
##    recorder, and the environment variable that points at an existing build.
##
## ## How "recorder absent" is simulated
##
## By running the real `ct` with `PATH` scrubbed to a directory that contains
## nothing, and with every `CODETRACER_*` recorder override cleared.  That is
## genuinely the end-user situation: `paths.nim` resolves every recorder at
## process start from those overrides and then from `PATH`, so a scrubbed
## environment is the same state as a machine where the recorders were never
## installed.  Nothing is stubbed and no production code is altered for the
## test — `ct` itself is invoked by absolute path and finds its own
## `db-backend-record` through `CODETRACER_PREFIX`, neither of which needs
## `PATH`.
##
## Mocking justification (workspace policy on mock objects): the "absent
## recorder" is produced by removing the recorders from the child process's
## environment, which is a real environment, not a test double. The cases about
## which recorder is CHOSEN, or about a recorder of the wrong version, use
## `/bin/sh` stand-ins that write a container made by the real trace writer: no
## real recorder can be asked to be stale, and telling two Python recorders
## apart needs each to say that it ran. `ci/test/python-recorder-smoke.sh`
## records through the real Python recorder.
##
## Compile and run:
##   nim c -r src/tests/cli/record_missing_recorder_test.nim

import std/[os, osproc, strutils, times, unittest]
import results
when NimMajor >= 2:
  import ../../db_connector/db_sqlite
else:
  import impure/db_sqlite
from codetracer_trace_writer/multi_stream_writer import
  initMultiStreamWriter, registerPath, registerStep, close, closeCtfs
import ../../common/lang
from ../../ct/trace/recorder_dispatch import developmentCheckout

const
  RecordTimeoutSeconds = 120
    ## A run that cannot find its recorder should fail immediately; this
    ## exists so a regression that hangs cannot wedge the lane.

proc repoRoot(): string =
  ## ``<repo>/src/tests/cli`` -> ``<repo>``
  currentSourcePath.parentDir.parentDir.parentDir.parentDir

proc ctBinary(): string =
  ## The same binary the CLI smoke lane uses
  ## (``ci/test/cli-record-smoke.sh``), so this test and that one cannot
  ## disagree about what "the ct binary" means.
  result = getEnv("CODETRACER_E2E_CT_PATH", "")
  if result.len > 0:
    return
  let buildDir = getEnv("CODETRACER_BUILD_DIR", repoRoot() / "src" / "build-debug-repro")
  result = buildDir / "bin" / "ct"

type
  MissingCase = object
    lang: Lang
    extension: string
    source: string          ## a minimal, syntactically valid program
    remedyFragments: seq[string]
      ## substrings the diagnostic MUST contain: the sibling repo and the
      ## override variable are what make the message actionable.

let
  StandInCp = findExe("cp", followSymlinks = false)
  StandInSleep = findExe("sleep", followSymlinks = false)
    ## The stand-in recorders below run with ``PATH`` scrubbed, so they name
    ## each tool by its absolute path, resolved here from the test's own
    ## ``PATH`` before any case scrubs it. ``/bin/cp`` and ``/bin/sleep`` are
    ## not there on every system: a NixOS host has ``/bin/sh`` and nothing
    ## else in ``/bin``. The link itself, not its target: coreutils is one
    ## program that acts as ``cp`` or ``sleep`` by the name it is run under.

doAssert StandInCp.len > 0 and StandInSleep.len > 0,
  "the stand-in recorders need cp and sleep on the test's PATH"

const MissingCases = [
  MissingCase(
    lang: LangPhp, extension: "php", source: "<?php\necho \"hi\\n\";\n",
    remedyFragments: @["codetracer-php-recorder",
                       "CODETRACER_PHP_RECORDER_EXTENSION"]),
  MissingCase(
    lang: LangRubyDb, extension: "rb", source: "puts \"hi\"\n",
    remedyFragments: @["codetracer-ruby-recorder",
                       "CODETRACER_RUBY_RECORDER_PATH"]),
  MissingCase(
    lang: LangJavascript, extension: "js", source: "console.log(\"hi\")\n",
    remedyFragments: @["codetracer-js-recorder",
                       "CODETRACER_JS_RECORDER_PATH"]),
  MissingCase(
    lang: LangElixir, extension: "exs", source: "IO.puts \"hi\"\n",
    remedyFragments: @["codetracer-beam-recorder",
                       "CODETRACER_BEAM_RECORDER_BIN"]),
  MissingCase(
    lang: LangErlang, extension: "erl",
    source: "main(_) -> io:format(\"hi~n\").\n",
    remedyFragments: @["codetracer-beam-recorder",
                       "CODETRACER_BEAM_RECORDER_BIN"]),
  MissingCase(
    lang: LangBash, extension: "sh", source: "echo hi\n",
    remedyFragments: @["codetracer-shell-recorders"]),
  MissingCase(
    lang: LangCairo, extension: "cairo", source: "fn main() {}\n",
    remedyFragments: @["codetracer-cairo-recorder",
                       "CODETRACER_CAIRO_RECORDER_PATH"]),
]

const ClearedOverrides = [
  # Every override `paths.nim` consults for a recorder. Clearing them plus
  # scrubbing PATH is what makes the child see "nothing installed".
  "CODETRACER_PHP_EXE_PATH", "CODETRACER_PHP_RECORDER_EXTENSION",
  "CODETRACER_PHP_RECORDER_PATH",
  "CODETRACER_RUBY_EXE_PATH", "CODETRACER_RUBY_RECORDER_PATH",
  "CODETRACER_JS_RECORDER_PATH", "CODETRACER_NODE_EXE_PATH",
  "CODETRACER_CT_NATIVE_REPLAY_CMD",
  "CODETRACER_BEAM_RECORDER_BIN", "CODETRACER_ELIXIR_RECORDER_BIN",
  "CODETRACER_ELIXIR_EXE_PATH", "CODETRACER_ESCRIPT_EXE_PATH",
  "CODETRACER_PYTHON_INTERPRETER", "PYTHON_EXECUTABLE", "PYTHONEXECUTABLE",
  "PYTHON", "CODETRACER_PYTHON_RECORDER_PATH",
  "CODETRACER_NOIR_EXE_PATH", "CODETRACER_WASM_VM_PATH",
  "CODETRACER_CT_MCR_CMD", "CODETRACER_CT_MCR_PATH",
  "CODETRACER_NATIVE_SERVER_RECORDER_PATH",
  "CODETRACER_CAIRO_RECORDER_PATH", "CODETRACER_MIDEN_RECORDER_PATH",
  "CODETRACER_MOVE_RECORDER_PATH", "CODETRACER_SOLANA_RECORDER_PATH",
  "CODETRACER_FUEL_RECORDER_PATH", "CODETRACER_CIRCOM_RECORDER_PATH",
  "CODETRACER_LEO_RECORDER_PATH", "CODETRACER_POLKAVM_RECORDER_PATH",
  "CODETRACER_TON_RECORDER_PATH", "CODETRACER_CARDANO_RECORDER_PATH",
  "CODETRACER_FLOW_RECORDER_PATH", "CODETRACER_EVM_RECORDER_PATH",
]

proc runCtWithoutRecorders(ct: string; ctArgs: seq[string]; emptyDir: string;
                           setVars: seq[(string, string)] = @[];
                           timeoutSeconds = RecordTimeoutSeconds):
    tuple[output: string, exitCode: int] =
  ## Run the real `ct` with ``ctArgs`` in an environment where no recorder can
  ## be found.  `env -i` is deliberately NOT used: `ct` needs HOME (for
  ## ~/.local/share/codetracer) and the loader variables the Nix-built
  ## binary was linked with, and the point of the test is the recorder
  ## lookup, not a hermetic environment.
  ##
  ## ``setVars`` is applied AFTER the overrides are cleared, so a case can
  ## point exactly one recorder override at a binary of its own.
  # `env` does the unsetting and the PATH replacement, so the scrubbed PATH
  # applies to `ct` ONLY.  Setting PATH in the shell instead would also hide
  # `timeout` from the shell itself, which silently turns every assertion
  # below into a check against "timeout: command not found".
  var cmd = "timeout " & $timeoutSeconds & " env"
  for name in ClearedOverrides:
    cmd.add(" -u " & name)
  for (name, value) in setVars:
    cmd.add(" " & name & "=" & quoteShell(value))
  cmd.add(" PATH=" & quoteShell(emptyDir))
  cmd.add(" " & quoteShell(ct))
  for arg in ctArgs:
    cmd.add(" " & quoteShell(arg))
  cmd.add(" 2>&1")
  execCmdEx(cmd)

proc runWithoutRecorders(ct, program, outDir, emptyDir: string;
                         extra: seq[string] = @[];
                         setVars: seq[(string, string)] = @[];
                         timeoutSeconds = RecordTimeoutSeconds):
    tuple[output: string, exitCode: int] =
  ## `ct record -o <outDir> <extra> <program>`, through
  ## ``runCtWithoutRecorders``.
  runCtWithoutRecorders(ct, @["record", "-o", outDir] & extra & @[program],
                        emptyDir, setVars, timeoutSeconds)

const
  StaleNargoVersion = "nargo version = 0.36.0-stale-fixture"
    ## What the fake recorder below prints for ``--version``, so the case can
    ## check that ``ct`` reports the RECORDER's version and not only the
    ## container's.

proc writeContainerAtVersion(root: string, version: int): string =
  ## A container written by the pinned writer (``codetracer-trace-format-nim``'s
  ## ``MultiStreamTraceWriter``, the library nargo links), with its container
  ## version byte (offset 5, ``ctfs-container.md`` §1) set to ``version``.
  ## That is exactly what a nargo built against an older writer leaves behind:
  ## the reader refuses it on that byte alone, before reading anything else.
  let fresh = root / "fresh.ct"
  let src = root / "main.nr"
  writeFile(src, "fn main() {}\n")
  var w = initMultiStreamWriter(fresh, src).get()
  let pathId = w.registerPath(src).get()
  w.registerStep(pathId, 1'u64, []).get()
  w.close().get()
  w.closeCtfs().get()
  var data = readFile(fresh)
  data[5] = char(version)
  result = root / ("container-v" & $version & ".ct")
  writeFile(result, data)

proc writeContainerWithMetaDatVersion(root: string, version: int): string =
  ## The pinned writer's container (``writeContainerAtVersion``'s
  ## ``fresh.ct``, at the container version this reader reads) with the
  ## ``meta.dat`` schema version -- the u16 after its ``CTMD`` magic
  ## (``internal-files.md`` §"Metadata (meta.dat)") -- set to ``version``.
  ## ``meta.dat`` is a few dozen bytes, so it sits whole in one block and is
  ## found by its magic and current version, which must occur exactly once.
  discard writeContainerAtVersion(root, 5)   # leaves the unpatched fresh.ct
  var data = readFile(root / "fresh.ct")
  let header = "CTMD" & char(7) & char(0)
  let at = data.find(header)
  doAssert at >= 0 and data.find(header, at + 1) < 0,
    "fixture: expected exactly one meta.dat v7 header in the writer's container"
  data[at + 4] = char(version and 0xff)
  data[at + 5] = char(version shr 8)
  result = root / ("metadat-v" & $version & ".ct")
  writeFile(result, data)

proc writeFakeNargo(root, container: string;
                    versionBody = "echo " & quoteShell(StaleNargoVersion) &
                                  "; exit 0"): string =
  ## A stand-in for a STALE nargo: ``nargo trace --out-dir <dir>`` copies
  ## ``container`` into ``<dir>`` and prints nargo's own success line, then
  ## exits 0 -- the reporter's sequence in #909.  ``--version`` runs
  ## ``versionBody``, by default answering like nargo does.  Only absolute
  ## paths are used: ``PATH`` is scrubbed.
  result = root / "stale-nargo"
  writeFile(result, "#!/bin/sh\n" &
    "if [ \"$1\" = \"--version\" ]; then " & versionBody & "; fi\n" &
    "out=\"\"\n" &
    "while [ $# -gt 0 ]; do\n" &
    "  if [ \"$1\" = \"--out-dir\" ]; then out=\"$2\"; fi\n" &
    "  shift\n" &
    "done\n" &
    quoteShell(StandInCp) & " " & quoteShell(container) &
      " \"$out/trace.ct\" || exit 3\n" &
    "echo \"Saved trace to $out\"\n")
  setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec})

type
  PythonFixture = object
    ## A Python program and three stand-in recorders for it.  Each appends the
    ## command line it was asked to RECORD with to ``log``, under its own name.
    dir, home, program, log: string
    interpreter: string
      ## answers `ct`'s import check, and records when it is given the program
      ## text that starts the recorder's module; logged as "interpreter module"
    standalone: string    ## a recorder executable that is not on PATH
    pathDir: string       ## a PATH holding `codetracer-python-recorder`

proc pythonFixture(dir: string, staleVersion = 0): PythonFixture =
  ## ``staleVersion`` != 0: the recorders write that container version.
  removeDir(dir)
  createDir(dir / "home")
  result = PythonFixture(
    dir: dir, home: dir / "home", program: dir / "program.py",
    log: dir / "ran.log", interpreter: dir / "venv" / "python",
    standalone: dir / "standalone" / "codetracer-python-recorder",
    pathDir: dir / "on-path")
  writeFile(result.program, "print('hi')\n")
  # `writeContainerAtVersion` also leaves the writer's own container, unpatched.
  let patched = writeContainerAtVersion(dir, staleVersion)
  let container = if staleVersion == 0: dir / "fresh.ct" else: patched
  for (name, exe) in [("interpreter", result.interpreter),
                      ("override", result.standalone),
                      ("path", result.pathDir / "codetracer-python-recorder")]:
    createDir(exe.parentDir)
    # The version is answered only through the arguments the real command
    # needs, so an interpreter asked for its OWN version is told apart.
    let ownVersion =
      if name == "interpreter": "Python 3.12" else: name & "-recorder 9.9"
    writeFile(exe, "#!/bin/sh\n" &
      "who='" & name & "'; version='" & ownVersion & "'\n" &
      "if [ \"$1\" = \"-c\" ]; then\n" &
      "  case \"$2\" in\n" &
      "    *CODETRACER_PYTHON_RECORDER_CHECK::*)\n" &
      "      echo 'CODETRACER_PYTHON_RECORDER_CHECK::{\"status\": \"ok\"}'; exit 0;;\n" &
      "    *'from codetracer_python_recorder.cli import main'*)\n" &
      "      who='" & name & " module'; version='" & name & "-recorder 9.9'\n" &
      "      shift 2;;\n" &
      "    *) echo \"unexpected program text: $2\"; exit 4;;\n" &
      "  esac\n" &
      "fi\n" &
      "if [ \"$*\" = \"--version\" ]; then echo \"$version\"; exit 0; fi\n" &
      "if [ \"$*\" = \"--help\" ]; then echo '[--out-dir DIR]'; exit 0; fi\n" &
      "echo \"$who $*\" >> " & quoteShell(result.log) & "\n" &
      "out=\"\"\n" &
      "while [ $# -gt 0 ]; do\n" &
      "  if [ \"$1\" = \"--out-dir\" ]; then out=\"$2\"; fi\n" &
      "  shift\n" &
      "done\n" &
      quoteShell(StandInCp) & " " & quoteShell(container) &
        " \"$out/trace.ct\" || exit 3\n")
    setFilePermissions(exe, {fpUserRead, fpUserWrite, fpUserExec})

proc ranLines(fx: PythonFixture): seq[string] =
  if fileExists(fx.log): readFile(fx.log).strip().splitLines() else: @[]

proc traceIndexRows(home: string): int =
  ## The rows of the trace index ``ct`` keeps under ``CODETRACER_HOME``
  ## (``$CODETRACER_HOME/data/trace_index.db``; ``trace_index.nim``,
  ## ``ct_home.nim``).  0 when no index, or no ``recordings`` table, exists yet:
  ## `ct` opens the file before it records, and creates the table only when
  ## it registers.  A "no row" check built on this is only worth something
  ## next to a run that DOES add one in the same home, which the #909 case's
  ## control arm is.
  let db = home / "data" / "trace_index.db"
  if not fileExists(db):
    return 0
  let conn = open(db, "", "", "")
  defer: conn.close()
  if conn.getValue(sql"SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'recordings'") == "0":
    return 0
  parseInt(conn.getValue(sql"SELECT COUNT(*) FROM recordings"))

proc writeNoirPackage(root: string): string =
  ## The smallest Noir package ``ct record`` detects as Noir: nargo traces
  ## the package it is run inside (``recorderInvocation``, EXCEPTION 3).
  result = root / "pkg"
  createDir(result / "src")
  writeFile(result / "Nargo.toml",
    "[package]\nname = \"pkg\"\ntype = \"bin\"\nauthors = [\"\"]\n\n[dependencies]\n")
  writeFile(result / "src" / "main.nr", "fn main() {}\n")

suite "ct record missing-recorder diagnostics":

  let ct = ctBinary()
  # `ct` has two texts, and which one it prints is decided by where it lies: a
  # build in a source tree names the recorder and its variable, a package says
  # that it can't record such programs. The cases below check the one of the `ct`
  # they run; "in a package: ..." checks a package's whatever `ct` that is.
  let inSourceTree = fileExists(ct) and
    developmentCheckout([ct.expandFilename.parentDir])
  echo "ct is ", (if inSourceTree: "a source tree's build" else: "a package's"),
    ": ", ct
  proc saysMissing(output, language, recorder: string): bool =
    if inSourceTree: recorder in output
    else: "this package can't record " & language & " programs yet." in output
  let scratch = getTempDir() / "ct-missing-recorder-test"
  let emptyDir = scratch / "empty-path"

  setup:
    createDir(emptyDir)

  test "the ct binary under test exists":
    # A missing binary would turn every assertion below into a vacuous pass
    # on an empty string, so it is checked once and loudly.
    if not fileExists(ct):
      echo "ERROR: no ct binary at ", ct
      echo "  build it with `just build-once`, or set CODETRACER_E2E_CT_PATH."
    check fileExists(ct)

  test "each language fails loudly and actionably when its recorder is absent":
    require fileExists(ct)
    for missing in MissingCases:
      checkpoint("language: " & missing.lang.toName)
      let dir = scratch / ($missing.lang)
      removeDir(dir)
      createDir(dir)
      let program = dir / ("program." & missing.extension)
      writeFile(program, missing.source)

      let (output, exitCode) = runWithoutRecorders(
        ct, program, dir / "out", emptyDir)
      checkpoint("ct output:\n" & output)

      # 1. Non-zero exit. `ct record app.php` used to print an error and
      #    exit 0, which no caller could detect.
      check exitCode != 0

      # 2. The message names the language — the SOURCE language, on its own
      #    axis (`displayName(slRuby) == "Ruby"`), not the `toName` of the
      #    member, which until LRS-4 spelled a language and a recording mode
      #    by hand in one string (`"Ruby(db)"`; it is `"Ruby"` now that the
      #    retired pair partner is gone).  Since LRS-2B the diagnostic is
      #    built from the selector, so this is what a user reads.
      check displayName(sourceLanguageOf(missing.lang)) in output

      # 3. The message names the remedy; a package has none to offer.
      if not inSourceTree:
        check output.saysMissing(displayName(sourceLanguageOf(missing.lang)), "")
      for fragment in (if inSourceTree: missing.remedyFragments else: @[]):
        checkpoint("  remedy must mention: " & fragment)
        check fragment in output

      # 4. And never silently falls through to a different backend.
      check "unsupported trace kind" notin output
      check "recordingId:" notin output

  test "in a package: what it can't record and what it can, with no word on building":
    require fileExists(ct)
    # The same programs away from the source tree, as a package has them.
    let package = scratch / "package"
    removeDir(package)
    createDir(package / "bin")
    for kind, path in walkDir(ct.parentDir.parentDir):
      if path.extractFilename != "bin": createSymlink(path, package / path.extractFilename)
    for kind, path in walkDir(ct.parentDir):
      let name = path.extractFilename
      if name in ["ct", "db-backend-record"]: copyFileWithPermissions(path, package / "bin" / name)
      else: createSymlink(path, package / "bin" / name)
    # It has the recorders of three languages. `nim` is on PATH, as at anybody's
    # who writes Nim; it makes neither Nim nor NimScript recordable.
    proc program(path: string): string =
      createDir(path.parentDir)
      writeFile(path, "#!/bin/sh\nexit 0\n")
      setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})
      path
    let tools = scratch / "package-tools"
    removeDir(tools)
    discard program(tools / "nim")
    let home = scratch / "package-home"
    createDir(home)
    let has = @[("CODETRACER_HOME", home), ("CODETRACER_PREFIX", package),
      ("CODETRACER_WASM_VM_PATH", program(scratch / "has" / "wazero")),
      ("CODETRACER_NOIR_EXE_PATH", program(scratch / "has" / "nargo")),
      ("CODETRACER_RUBY_EXE_PATH", program(scratch / "has" / "ruby")),
      ("CODETRACER_RUBY_RECORDER_PATH", program(scratch / "has" / "codetracer-ruby-recorder"))]
    proc record(name, source: string; vars: seq[(string, string)] = @[];
                extra: seq[string] = @[]): tuple[output: string, exitCode: int] =
      let file = scratch / name
      writeFile(file, source)
      result = runWithoutRecorders(package / "bin" / "ct", file,
        scratch / ("out-" & name), tools, extra = extra, setVars = has & vars)
      checkpoint("ct record " & extra.join(" ") & " " & name & ":\n" & result.output)
    proc clean(output: string): bool =
      ## No word for our own developers, no internal name, nothing said twice.
      for word in ["build it", "direnv", "detect-siblings", "` repo", "github.com",
                   "`just ", "Lang", "Assuming"]:
        if word in output:
          checkpoint("must not say: " & word)
          return false
      output.count("it can record") <= 1

    const All = "it can record Noir, Ruby and WebAssembly programs."
    for (name, file, source) in [
        ("JavaScript", "p.js", "console.log(1)\n"), ("PHP", "p.php", "<?php echo 1;\n"),
        ("native", "p.c", "int main() { return 0; }\n"), ("Nim", "p.nim", "echo 1\n")]:
      checkpoint(name)
      let (output, exitCode) = record(file, source)
      check exitCode != 0
      check ("this package can't record " & name & " programs yet.") in output
      check All in output
      check output.clean
      if name == "JavaScript":
        check "CODETRACER_JS_RECORDER_PATH=" in output
      if name == "native":
        check exitCode == 1
        check "CODETRACER_CT_NATIVE_REPLAY_CMD=" in output
    # A native recorder that only the variable names is in the list as well.
    let withNative = record("p.js", "console.log(1)\n", @[(
      "CODETRACER_CT_NATIVE_REPLAY_CMD", program(scratch / "has" / "ct-native-replay"))])
    check "it can record native, Noir, Ruby and WebAssembly programs." in withNative.output
    # A variable that is refused: its own line, and not that the package can't.
    let refused = record("p.js", "console.log(1)\n",
                         @[("CODETRACER_JS_RECORDER_PATH", scratch / "absent.js")])
    check refused.exitCode != 0
    check "there is no such file" in refused.output
    check "this package can't record" notin refused.output
    # Also one that nothing else speaks of, and one with an older name: the line
    # names the variable that is set, and no second one is advised.
    let absent = scratch / "absent-recorder"
    for (file, source, variable) in [
        ("p.php", "<?php echo 1;\n", "CODETRACER_PHP_RECORDER_EXTENSION"),
        ("p.nim", "echo 1\n", "CODETRACER_CT_MCR_PATH"),
        ("p.exs", "IO.puts 1\n", "CODETRACER_ELIXIR_RECORDER_BIN"),
        ("p.c", "int main() { return 0; }\n", "CODETRACER_CT_NATIVE_REPLAY_CMD")]:
      let (output, exitCode) = record(file, source, @[(variable, absent)])
      check exitCode != 0
      check (variable & " is set to '" & absent & "', which cannot be used") in output
      check "this package can't record" notin output
      check "=/path/to" notin output
    # Not a program of any kind.
    let unknown = record("notes.txt", "milk, eggs\n")
    check unknown.exitCode != 0
    check "programs yet" notin unknown.output
    check unknown.output.clean
    # The desktop window runs `ct build` before `ct record` for whatever it does
    # not recognize, and goes on only when that ends with 0.
    let noir = scratch / "noir-project"
    createDir(noir)
    writeFile(noir / "Nargo.toml", "[package]\nname = \"p\"\ntype = \"bin\"\n")
    let cargo = scratch / "wasm-project"
    createDir(cargo / ".cargo")
    writeFile(cargo / "Cargo.toml", "[package]\nname = \"p\"\nversion = \"0.1.0\"\n")
    writeFile(cargo / ".cargo" / "config.toml",
              "[build]\ntarget = \"wasm32-unknown-unknown\"\n")
    let wasm = scratch / "p.wasm"
    writeFile(wasm, "\0asm\1\0\0\0")
    for program in [noir, cargo, wasm]:
      let (output, status) = runCtWithoutRecorders(
        package / "bin" / "ct", @["build", program], tools, setVars = has)
      checkpoint("ct build " & program & ":\n" & output)
      check status == 0
      check "this package can't record native programs yet." in output
    # A server in a language that has no server recording.
    let server = record("p.nim", "echo 1\n", extra = @["--server"])
    check server.exitCode != 0
    check "this package can record Ruby servers." in server.output
    check "record the run without --server" in server.output
    check server.output.clean

    # `ct doctor` and `ct record` say the same of the same Python.
    let python = scratch / "package-python" / "python"
    createDir(python.parentDir)
    for (answer, said) in [
        ("{\\\"status\\\": \\\"missing\\\"}", "is not installed for interpreter"),
        ("{\\\"status\\\": \\\"ok\\\", \\\"too_old\\\": true, \\\"version\\\": \\\"0.3.0\\\"}",
         "is version 0.3.0, which is too old")]:
      writeFile(python, "#!/bin/sh\necho \"CODETRACER_PYTHON_RECORDER_CHECK::" & answer & "\"\n")
      setFilePermissions(python, {fpUserRead, fpUserWrite, fpUserExec})
      let vars = @[("CODETRACER_PYTHON_INTERPRETER", python)]
      let recorded = record("p.py", "print(1)\n", vars)
      let (doctor, status) = runCtWithoutRecorders(
        package / "bin" / "ct", @["doctor", "python"], tools, setVars = has & vars)
      checkpoint("ct doctor python:\n" & doctor)
      check status != 0
      check "FAIL" in doctor
      check "not started" notin doctor
      for output in [recorded.output, doctor]:
        check said in output
        check "pip install" notin output
        check "was not on PyPI when this package was made" in output

  test "a recorder that writes a refused container version is named, with both versions, and no re-record advice (#909)":
    require fileExists(ct)
    # GitHub #909: `ct record test-programs/noir_space_ship` -- nargo printed
    # `Saved trace to ...` and exited 0, then `ct` failed with the READER's
    # text, "CTFS container version 4 is not readable: this reader reads
    # versions 5 and 6. Re-record the trace".  Re-recording ran the same nargo
    # and wrote version 4 again.  The container is seconds old; the recorder
    # is what is old.  `CLI/ct/record.md` §"Corner Cases": "Recorder present
    # but wrong version.  Report both versions; do not attempt a
    # compatibility shim."  So the refusal stays (non-zero exit, nothing
    # registered), but the message names the recorder `ct` ran, its own
    # version, the container version it wrote and the ones this `ct` reads,
    # and the override that points `ct` at another recorder.
    let dir = scratch / "stale-recorder"
    removeDir(dir)
    createDir(dir)
    let container = writeContainerAtVersion(dir, 4)
    let nargo = writeFakeNargo(dir, container)
    let pkg = writeNoirPackage(dir)
    let home = dir / "home"
    createDir(home)

    let (output, exitCode) = runWithoutRecorders(
      ct, pkg, dir / "out", emptyDir,
      setVars = @[("CODETRACER_NOIR_EXE_PATH", nargo),
                  ("CODETRACER_HOME", home)])
    checkpoint("ct output:\n" & output)

    # The fake recorder really ran and succeeded: this is #909's sequence,
    # not a missing-recorder failure.
    check "Saved trace to" in output
    check "was not found" notin output

    # The refusal stays, and nothing is registered: no row in the trace
    # index of this run's own home.
    check exitCode != 0
    check "recordingId:" notin output
    check traceIndexRows(home) == 0

    # Both versions: the container version the recorder wrote, the ones this
    # reader reads, and the recorder's own `--version`.
    check "version 4" in output
    check "5 and 6" in output
    check StaleNargoVersion in output

    # The recorder, by the path `ct` ran, and the way to point at another.
    check nargo in output
    check "CODETRACER_NOIR_EXE_PATH" in output

    # And not the advice that cannot work: re-recording runs the same binary.
    check "Re-record the trace" notin output
    # It is the recorder that is behind, not `ct`.
    check "the recorder is out of date" in output
    check "update ct" notin output

    # The control: the same writer's container at its OWN version, through
    # the same fake recorder, records and registers.  So the refusal above is
    # the version byte's doing, not the fixture's or the fake recorder's.
    createDir(dir / "current")
    let currentNargo = writeFakeNargo(dir / "current",
      dir / "fresh.ct") # `writeContainerAtVersion` left the unpatched one here
    let (controlOutput, controlExit) = runWithoutRecorders(
      ct, pkg, dir / "out-current", emptyDir,
      setVars = @[("CODETRACER_NOIR_EXE_PATH", currentNargo),
                  ("CODETRACER_HOME", home)])
    checkpoint("control ct output:\n" & controlOutput)
    check controlExit == 0
    check "recordingId:" in controlOutput
    check "is not readable" notin controlOutput
    # ...and its row lands in the index the refused run was checked against,
    # so `traceIndexRows(home) == 0` above could see a row had there been one.
    check traceIndexRows(home) == 1

  test "a recorder that writes a NEWER container version than ct reads is named, and the advice is to update ct (#909 review)":
    require fileExists(ct)
    # The other direction of #909: the recorder writes container version 7
    # and this `ct` reads 5 and 6.  The container is just as fresh, but now
    # it is `ct` that is behind -- pointing `ct` at "a current recorder"
    # would replace the one part that is current.
    let dir = scratch / "newer-recorder"
    removeDir(dir)
    createDir(dir)
    let nargo = writeFakeNargo(dir, writeContainerAtVersion(dir, 7))
    let pkg = writeNoirPackage(dir)
    let home = dir / "home"
    createDir(home)

    let (output, exitCode) = runWithoutRecorders(
      ct, pkg, dir / "out", emptyDir,
      setVars = @[("CODETRACER_NOIR_EXE_PATH", nargo),
                  ("CODETRACER_HOME", home)])
    checkpoint("ct output:\n" & output)
    check "Saved trace to" in output
    check exitCode != 0
    check "recordingId:" notin output
    check traceIndexRows(home) == 0
    # Both versions, still.
    check "version 7" in output
    check "5 and 6" in output
    check StaleNargoVersion in output
    check nargo in output
    # The stale party is `ct`.
    check "update ct" in output
    check "the recorder is out of date" notin output
    check "Re-record the trace" notin output

  test "a recorder that writes a refused meta.dat version is named, older or newer than ct reads (#909 review)":
    require fileExists(ct)
    # The second version `ct` gates on: the container version is one it
    # reads, the `meta.dat` schema version is not.  Older (6): the recorder
    # is behind.  Newer (8): `ct` is.
    for (version, recorderBehind) in [(6, true), (8, false)]:
      checkpoint("meta.dat version " & $version)
      let dir = scratch / ("metadat-v" & $version)
      removeDir(dir)
      createDir(dir)
      let nargo = writeFakeNargo(dir, writeContainerWithMetaDatVersion(dir, version))
      let pkg = writeNoirPackage(dir)
      let home = dir / "home"
      createDir(home)

      let (output, exitCode) = runWithoutRecorders(
        ct, pkg, dir / "out", emptyDir,
        setVars = @[("CODETRACER_NOIR_EXE_PATH", nargo),
                    ("CODETRACER_HOME", home)])
      checkpoint("ct output:\n" & output)
      check "Saved trace to" in output
      check exitCode != 0
      check traceIndexRows(home) == 0
      check ("meta.dat version " & $version) in output
      check "version 7 only" in output
      check nargo in output
      check StaleNargoVersion in output
      check "Re-record the trace" notin output
      if recorderBehind:
        check "the recorder is out of date" in output
        check "update ct" notin output
      else:
        check "update ct" in output
        check "the recorder is out of date" notin output

  test "a recorder whose --version hangs does not hold up the refusal beyond the probe's cap (#909 review)":
    require fileExists(ct)
    # `ct` asks the recorder for its `--version` only to REPORT it, after the
    # refusal is already decided, and caps that at 5 s
    # (`recorder_version_probe.RecorderVersionProbeTimeoutMs`).  A recorder
    # that is a `/bin/sh` wrapper (nargo often is one) and whose `--version`
    # child outlives the cap must not make `ct` wait for that child: the
    # review measured 20 s for `sleep 20; echo late`.  The fake sleeps 40 s;
    # the run gets 90 s, so a `ct` that waits it out is still red by name,
    # on the elapsed time, and a wedged one by the 124 watchdog.
    let dir = scratch / "hanging-version"
    removeDir(dir)
    createDir(dir)
    let nargo = writeFakeNargo(dir, writeContainerAtVersion(dir, 4),
                               versionBody = quoteShell(StandInSleep) &
                                 " 40; echo late; exit 0")
    let pkg = writeNoirPackage(dir)
    let home = dir / "home"
    createDir(home)

    let started = epochTime()
    let (output, exitCode) = runWithoutRecorders(
      ct, pkg, dir / "out", emptyDir,
      setVars = @[("CODETRACER_NOIR_EXE_PATH", nargo),
                  ("CODETRACER_HOME", home)],
      timeoutSeconds = 90)
    let elapsed = epochTime() - started
    checkpoint("ct output:\n" & output)
    checkpoint("elapsed: " & formatFloat(elapsed, ffDecimal, 1) & " s")
    check exitCode != 124                       # the watchdog did not fire
    check exitCode != 0
    check "Saved trace to" in output
    check "reported no version" in output
    check "late" notin output
    # The 5 s cap, 1 s between the probe's SIGTERM and SIGKILL, and the
    # recording itself, with slack for a loaded host: far below 40 s.
    check elapsed < 5.0 + 1.0 + 10.0

  test "a recorder whose --version fails is reported as giving no version (#909 review)":
    require fileExists(ct)
    # An error text is not a version: quoting it as "reports: ..." puts the
    # recorder's complaint where its version belongs.
    let dir = scratch / "failing-version"
    removeDir(dir)
    createDir(dir)
    let nargo = writeFakeNargo(dir, writeContainerAtVersion(dir, 4),
      versionBody = "echo 'error: unrecognized option --version'; exit 2")
    let pkg = writeNoirPackage(dir)
    let home = dir / "home"
    createDir(home)

    let (output, exitCode) = runWithoutRecorders(
      ct, pkg, dir / "out", emptyDir,
      setVars = @[("CODETRACER_NOIR_EXE_PATH", nargo),
                  ("CODETRACER_HOME", home)])
    checkpoint("ct output:\n" & output)
    check exitCode != 0
    check "Saved trace to" in output
    check "reported no version" in output
    check "unrecognized option" notin output

  test "Python: each way of naming a recorder records, in order, with nothing else on PATH":
    require fileExists(ct)
    # The defect: `ct record app.py` accepted CODETRACER_PYTHON_INTERPRETER,
    # then looked for the recorder on PATH only, and its error told the user
    # to set the two variables it had just ignored.  Each row sets what a user
    # would set and checks, from the stand-ins' own log, WHICH command ran.
    let rows = [
      # (interpreter variable, recorder variable, command on PATH, who runs)
      (true, false, false, "interpreter"),
      (false, true, false, "override"),
      (true, true, true, "override"),
      (true, false, true, "interpreter"),
      (false, false, true, "path")]
    for i, (useInterpreter, useOverride, usePath, expected) in rows:
      checkpoint("row " & $i & ": expects " & expected)
      let fx = pythonFixture(scratch / ("python-" & $i))
      var vars = @[("CODETRACER_HOME", fx.home)]
      if useInterpreter:
        vars.add(("CODETRACER_PYTHON_INTERPRETER", fx.interpreter))
      if useOverride:
        vars.add(("CODETRACER_PYTHON_RECORDER_PATH", fx.standalone))
      let (output, exitCode) = runWithoutRecorders(
        ct, fx.program, fx.dir / "out",
        (if usePath: fx.pathDir else: emptyDir), setVars = vars)
      checkpoint("ct output:\n" & output)
      check exitCode == 0
      check "recordingId:" in output
      check traceIndexRows(fx.home) == 1
      let ran = fx.ranLines()
      checkpoint("ran:\n" & ran.join("\n"))
      check ran.len == 1
      if ran.len == 1:
        check ran[0].startsWith(expected & " ")
        check "--out-dir" in ran[0]
        check ran[0].startsWith("interpreter module ") == (expected == "interpreter")

  test "Python: a wrong CODETRACER_PYTHON_RECORDER_PATH is an error naming it, not a fall-through":
    require fileExists(ct)
    let fx = pythonFixture(scratch / "python-wrong-override")
    let plainFile = fx.dir / "trace.py"
    writeFile(plainFile, "pass\n")
    # Both other ways would record (the rows above), so anything but an error
    # here means the variable was passed over.
    for value in [fx.dir / "absent", plainFile]:
      checkpoint("override: " & value)
      let (output, exitCode) = runWithoutRecorders(
        ct, fx.program, fx.dir / "out", fx.pathDir,
        setVars = @[("CODETRACER_HOME", fx.home),
                    ("CODETRACER_PYTHON_INTERPRETER", fx.interpreter),
                    ("CODETRACER_PYTHON_RECORDER_PATH", value)])
      checkpoint("ct output:\n" & output)
      check exitCode != 0
      check "CODETRACER_PYTHON_RECORDER_PATH is set to" in output
      check value in output
      check "recordingId:" notin output
      check fx.ranLines().len == 0

  test "Python: a directory in CODETRACER_PYTHON_RECORDER_PATH is reported once, and the interpreter records":
    require fileExists(ct)
    # Test and CI tooling sets the variable to the recorder's repository.
    let fx = pythonFixture(scratch / "python-directory-override")
    const Reported = "CODETRACER_PYTHON_RECORDER_PATH names a directory, not a recorder executable"
    let (output, exitCode) = runWithoutRecorders(
      ct, fx.program, fx.dir / "out", emptyDir,
      setVars = @[("CODETRACER_HOME", fx.home),
                  ("CODETRACER_PYTHON_INTERPRETER", fx.interpreter),
                  ("CODETRACER_PYTHON_RECORDER_PATH", fx.dir)])
    checkpoint("ct output:\n" & output)
    check exitCode == 0
    check "recordingId:" in output
    # Once, though `ct` and `db-backend-record` both resolve the recorder.
    check output.count(Reported) == 1
    check "using the interpreter instead" in output
    let ran = fx.ranLines()
    check ran.len == 1
    if ran.len == 1:
      check ran[0].startsWith("interpreter ")

    # With nothing else to use it is an error, and the directory is in it.
    let (failed, failedExit) = runWithoutRecorders(
      ct, fx.program, fx.dir / "out-none", emptyDir,
      setVars = @[("CODETRACER_HOME", fx.home),
                  ("CODETRACER_PYTHON_RECORDER_PATH", fx.dir)])
    checkpoint("ct output with nothing else:\n" & failed)
    check failedExit != 0
    check Reported in failed
    check fx.dir in failed
    check "recordingId:" notin failed

  test "JavaScript: the recorder that CODETRACER_JS_RECORDER_PATH names is the one that runs":
    require fileExists(ct)
    let dir = scratch / "js-variable"
    removeDir(dir)
    createDir(dir / "home")
    createDir(dir / "repository")
    discard writeContainerAtVersion(dir, 5)     # leaves the writer's fresh.ct
    let program = dir / "program.js"
    writeFile(program, "console.log(1)\n")
    proc standIn(path, who: string) =
      writeFile(path, "#!/bin/sh\necho \"" & who & " $*\" >> " &
        quoteShell(dir / "ran.log") & "\nout=\"\"\n" &
        "while [ $# -gt 0 ]; do\n" &
        "  if [ \"$1\" = \"--out-dir\" ]; then out=\"$2\"; fi\n  shift\ndone\n" &
        quoteShell(StandInCp) & " " & quoteShell(dir / "fresh.ct") &
        " \"$out/trace.ct\" || exit 3\n")
      setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})
    standIn(dir / "recorder", "recorder")
    standIn(dir / "node", "node")
    # As `tsc` leaves it: not executable. The stand-in node does not read it.
    writeFile(dir / "index.js", "#!/usr/bin/env node\n")
    for (value, ran) in [(dir / "recorder", "recorder record "),
                         (dir / "index.js", "node " & dir / "index.js" & " record ")]:
      checkpoint(value)
      removeFile(dir / "ran.log")
      let (output, exitCode) = runWithoutRecorders(
        ct, program, dir / ("out-" & value.extractFilename), emptyDir,
        setVars = @[("CODETRACER_HOME", dir / "home"),
                    ("CODETRACER_NODE_EXE_PATH", dir / "node"),
                    ("CODETRACER_JS_RECORDER_PATH", value)])
      checkpoint("ct output:\n" & output)
      check exitCode == 0
      check "recordingId:" in output
      check fileExists(dir / "ran.log")
      if fileExists(dir / "ran.log"): check readFile(dir / "ran.log").startsWith(ran)
    # None of these is a recorder, and each is said by its own line. The last
    # needs node, and there is none.
    removeFile(dir / "ran.log")
    writeFile(dir / "plain", "not executable\n")
    for (value, said) in [(dir / "absent.js", "there is no such file"),
                          (dir / "absent", "not a program that can be started"),
                          (dir / "plain", "not a program that can be started"),
                          (dir / "repository", "not a program that can be started"),
                          ("tools/js", "not an absolute path"),
                          (dir / "index.js", "`node` was not found")]:
      checkpoint(value)
      let (output, exitCode) = runWithoutRecorders(
        ct, program, dir / "out-none", emptyDir,
        setVars = @[("CODETRACER_HOME", dir / "home"),
                    ("CODETRACER_JS_RECORDER_PATH", value)])
      checkpoint("ct output:\n" & output)
      check exitCode != 0
      check "recordingId:" notin output
      check said in output
    check not fileExists(dir / "ran.log")

  test "Python: with no recorder at all, the error names only remedies that work":
    require fileExists(ct)
    let fx = pythonFixture(scratch / "python-none")
    let (output, exitCode) = runWithoutRecorders(
      ct, fx.program, fx.dir / "out", emptyDir,
      setVars = @[("CODETRACER_HOME", fx.home)])
    checkpoint("ct output:\n" & output)
    check exitCode != 0
    check "recordingId:" notin output
    # The two variables, which the first two rows above show do work...
    check "CODETRACER_PYTHON_INTERPRETER=" in output
    check "CODETRACER_PYTHON_RECORDER_PATH=" in output
    # ...and not the PyPI release, whose recorder has no `--out-dir`.
    check "pip install codetracer_python_recorder" notin output

  test "Python: `ct record-test` on a pytest test uses the same command":
    require fileExists(ct)
    for viaOverride in [false, true]:
      checkpoint("via the override: " & $viaOverride)
      let fx = pythonFixture(scratch / ("python-pytest-" & $viaOverride))
      let (output, exitCode) = runCtWithoutRecorders(
        ct, @["record-test", "test_a", fx.program, "1", "0"], emptyDir,
        setVars = @[("CODETRACER_HOME", fx.home),
                    (if viaOverride: ("CODETRACER_PYTHON_RECORDER_PATH", fx.standalone)
                     else: ("CODETRACER_PYTHON_INTERPRETER", fx.interpreter))])
      checkpoint("ct output:\n" & output)
      check exitCode == 0
      check "recordingId:" in output
      let ran = fx.ranLines()
      checkpoint("ran:\n" & ran.join("\n"))
      check ran.len == 1
      if ran.len == 1:
        check ran[0].startsWith(if viaOverride: "override " else: "interpreter ")
        check ("--pytest " & fx.program & "::test_a") in ran[0]

  test "Python: a stale recorder run as a module is named by the command that ran":
    require fileExists(ct)
    let fx = pythonFixture(scratch / "python-stale", staleVersion = 4)
    let (output, exitCode) = runWithoutRecorders(
      ct, fx.program, fx.dir / "out", emptyDir,
      setVars = @[("CODETRACER_HOME", fx.home),
                  ("CODETRACER_PYTHON_INTERPRETER", fx.interpreter)])
    checkpoint("ct output:\n" & output)
    check exitCode != 0
    check "recordingId:" notin output
    check "the recorder is out of date" in output
    # The recorder's version, not the interpreter's.
    check (fx.interpreter & " -m codetracer_python_recorder --version` reports: " &
           "interpreter-recorder 9.9") in output
    check "first on PATH" notin output
    # `ct` starts the module with a program text; that is not for reading.
    check "sys.path" notin output

  test "Python: a stale recorder named by the override is not blamed on PATH":
    require fileExists(ct)
    let fx = pythonFixture(scratch / "python-stale-override", staleVersion = 4)
    let (output, exitCode) = runWithoutRecorders(
      ct, fx.program, fx.dir / "out", emptyDir,
      setVars = @[("CODETRACER_HOME", fx.home),
                  ("CODETRACER_PYTHON_RECORDER_PATH", fx.standalone)])
    checkpoint("ct output:\n" & output)
    check exitCode != 0
    check "the recorder is out of date" in output
    check "override-recorder 9.9" in output
    check "set CODETRACER_PYTHON_RECORDER_PATH=" in output
    check "first on PATH" notin output

  test "no trace is registered for a recording that never happened":
    require fileExists(ct)
    let dir = scratch / "no-trace"
    removeDir(dir)
    createDir(dir)
    let program = dir / "program.php"
    writeFile(program, "<?php\necho \"hi\\n\";\n")
    let outDir = dir / "out"

    let (output, exitCode) = runWithoutRecorders(ct, program, outDir, emptyDir)
    checkpoint("ct output:\n" & output)
    check exitCode != 0

    # The old failure mode left an output folder behind and a row in the
    # trace index, so `ct list` showed a recording that could not be opened.
    var produced: seq[string] = @[]
    if dirExists(outDir):
      for path in walkDirRec(outDir):
        produced.add(path)
    checkpoint("files under " & outDir & ": " & produced.join(", "))
    check produced.len == 0

  test "--server on a language without server support is rejected":
    require fileExists(ct)
    let dir = scratch / "server-unsupported"
    removeDir(dir)
    createDir(dir)
    # `.nr` is a language with a real recorder but no server story, so this
    # exercises the --server guard rather than the missing-recorder guard.
    let program = dir / "program.nr"
    writeFile(program, "fn main() {}\n")

    let (output, exitCode) = runWithoutRecorders(
      ct, program, dir / "out", emptyDir, extra = @["--server"])
    checkpoint("ct output:\n" & output)
    check exitCode != 0
    check "--server" in output
    check displayName(sourceLanguageOf(LangNoir)) in output

  test "--lang ruby names the working Ruby recorder, and --lang ruby(db) is announced as deprecated (LRS-4, Q6)":
    require fileExists(ct)
    # Before LRS-4 `--lang ruby` named `LangRuby`, the retired rr backend, and
    # `ct record --lang ruby foo.rb` printed "CodeTracer has no recorder for
    # Ruby" with advice to "pass `--lang ruby(db)`".  Now both spellings reach
    # the Ruby recorder -- which is absent here, so the diagnostic is the
    # MISSING-RECORDER one naming `codetracer-ruby-recorder`, not the retired
    # one -- and only the deprecated spelling gets a note.
    let dir = scratch / "lang-ruby-q6"
    removeDir(dir)
    createDir(dir)
    let program = dir / "program.rb"
    writeFile(program, "puts 1\n")
    let note = deprecatedLangSpellingNote("ruby(db)")
    check note.len > 0

    let (plain, plainExit) = runWithoutRecorders(
      ct, program, dir / "out-ruby", emptyDir, extra = @["--lang", "ruby"])
    checkpoint("ct --lang ruby output:\n" & plain)
    check plainExit != 0
    check plain.saysMissing("Ruby", "codetracer-ruby-recorder")
    check "retired" notin plain
    check "no recorder for Ruby" notin plain
    check note notin plain

    let (aliased, aliasedExit) = runWithoutRecorders(
      ct, program, dir / "out-rubydb", emptyDir, extra = @["--lang", "ruby(db)"])
    checkpoint("ct --lang ruby(db) output:\n" & aliased)
    check aliasedExit != 0
    check aliased.saysMissing("Ruby", "codetracer-ruby-recorder")
    check note in aliased
    check aliased.count(note) == 1     # once: ct prints it, db-backend-record does not

    # WHAT THIS CASE CAN AND CANNOT SEE (test-integrity note, LRS-4 review).
    # `ct` here is whatever `src/build-debug-repro/bin/ct` currently is, and no lane
    # in this file builds it (`test-cli-record` depends on `vm-test-prereqs`,
    # which only runs the tailwind extract).  A ct built BEFORE LRS-4 is
    # caught: it prints "no recorder for Ruby" / "retired" and the three
    # `notin` checks above go red.  A ct built from a tree where only the
    # `stderr.writeLine(deprecationNote)` call was removed is NOT caught —
    # the stale binary still prints the note and this case still passes.  The
    # guard for that mutation is therefore NOT here but in
    # `record_backend_selection_test.nim`, which pins the call site in
    # `src/ct/trace/record.nim`'s source and needs no binary at all; if the
    # note's production call site is ever asserted only through a shipped
    # binary again, the assertion becomes conditional on a rebuild nobody
    # scheduled.  An mtime freshness gate — the shape
    # `ci/test/desktop-capabilities-dispatch.sh` uses, where a core older
    # than `help_delegate.nim` is a HARD failure — is deliberately NOT added
    # here: that lane documents `just build-once` as a prerequisite, while
    # `just test-cli-record` never builds `ct` at all (it depends only on
    # `vm-test-prereqs`, the tailwind extract), so the same gate would fail
    # the lane for every developer who edits `record.nim` and runs the tests,
    # which is this lane's normal flow.  Mtime is a poor proxy here for a
    # second reason: the verification workflow copies sources in after
    # building, so a current binary routinely looks older than the
    # byte-identical sources it was built from.

  test "an unrecognised --lang is REFUSED, not read as 'no language given' (LRS-5, at review)":
    require fileExists(ct)
    # The defect, found at LRS-5's second-deletion-round review by running the
    # binary rather than the suites.  `toLang` answers `LangUnknown` for a
    # spelling it does not have, and `detectTarget`'s first line reads
    # `LangUnknown` as "no language was given" and runs detection anyway --
    # so `--lang typo ./crate` recorded the crate NATIVELY, with no
    # diagnostic and a zero exit, exactly as if the flag had been omitted.
    # Measured before the fix: `--lang typo` and the bare invocation produced
    # byte-identical output.
    #
    # It is the same class of defect this repository already settled for
    # `--backend` (`record_backend_selection_test.nim`, and `ct-mcr/record.md`:
    # "refuse to start when the requested configuration cannot be honored,
    # rather than silently downgrading"), and LRS-5 walked right up to it:
    # removing the `polkavm` / `solana` spellings with their `Lang` members
    # would have deleted `ct record` for those two targets THROUGH this
    # fall-through.  The spellings were kept; the hole was not closed, and is
    # closed here.
    let dir = scratch / "lang-unrecognised"
    removeDir(dir)
    createDir(dir)
    let program = dir / "program.rb"
    writeFile(program, "puts 1\n")

    let (refused, refusedExit) = runWithoutRecorders(
      ct, program, dir / "out-typo", emptyDir, extra = @["--lang", "definitely-not-a-language"])
    checkpoint("ct --lang definitely-not-a-language output:\n" & refused)
    check refusedExit != 0
    check "definitely-not-a-language" in refused
    # It must say it will not guess, and it must say what IS accepted.
    check "neither a language nor a target" in refused
    check "ruby" in refused
    check "polkavm" in refused
    # ...and it must refuse BEFORE doing any work: no recorder was looked up,
    # so the missing-recorder diagnostic must not appear.
    check not refused.saysMissing("Ruby", "codetracer-ruby-recorder")

    # The control: the same target with NO `--lang` still gets as far as the
    # recorder lookup.  Before the fix these two outputs were identical.
    let (bare, _) = runWithoutRecorders(
      ct, program, dir / "out-bare", emptyDir)
    checkpoint("ct (no --lang) output:\n" & bare)
    check bare.saysMissing("Ruby", "codetracer-ruby-recorder")
    check refused != bare

    # The two ISA-only spellings are NOT refused: they name a target rather
    # than a language, which is exactly why they survived the deletion round
    # and why this guard cannot simply test `toLang(...) == LangUnknown`.
    # Asserted on a plain Rust crate -- the shape a Solana or PolkaVM program
    # really has, and the one that would be read as native Rust if the
    # spelling ever stopped resolving.
    let crate = dir / "crate"
    createDir(crate)
    createDir(crate / "src")
    writeFile(crate / "Cargo.toml", "[package]\nname = \"prog\"\n")
    writeFile(crate / "src" / "main.rs", "fn main() {}\n")
    for spelling in ["polkavm", "solana"]:
      checkpoint("--lang " & spelling)
      check isKnownLangSpelling(spelling)
      check toLang(spelling) == LangUnknown     # ...and still no language
      let (accepted, acceptedExit) = runWithoutRecorders(
        ct, crate, dir / ("out-" & spelling), emptyDir,
        extra = @["--lang", spelling])
      checkpoint("ct --lang " & spelling & " output:\n" & accepted)
      check acceptedExit != 0                   # no recorder on the scrubbed PATH
      check "neither a language nor a target" notin accepted
      check accepted.saysMissing(
        (if spelling == "solana": "Solana" else: "PolkaVM"),
        "codetracer-" & spelling & "-recorder")
