## record_registered_axes_test.nim
##
## The four axes `ct` registers a recording under, read back from the trace
## index exactly as the replay reads them, through the real `ct` binary.
##
## ## Why the stored cell matters
##
## `recordings.lang` holds the recording's cell
## (`<language>-<isa>-<toolchain>-<approach>`, `target_axes.encodeAxesToken`).
## The replay decodes it into `Trace.language` / `Trace.approach` and asks
## `materializedReplayFor` whether the recording is a materialized trace; the
## REPL, `lineStepJump` and the default calltrace mode all follow that answer.
## So a cell that names the wrong recorder opens the recording the wrong way.
## This file asserts the cell for the Nim recordings `ct` registers:
##
## 1. `ct record hello.nims` is recorded by the Nim VM (`nim e --trace:`).
##    Its cell must say so -- `nim-nimvm-unknown-instrumented` -- and it used
##    to be `nim-native-unknown-mcr`, the compiled `.nim` flow's: `recordNim`
##    registered the recording from the language alone, and the language's
##    default is the compiled flow.  The dispatcher had already selected the
##    VM recorder; it is that selection which is now registered.
## 2. `ct import` of an rr capture of a Nim binary must register approach
##    `rr` (`nim-native-unknown-rr`).  The import path used the language's
##    default approach (`mcr`), and since every Nim recording answered
##    "materialized", the rr capture opened with the materialized REPL and
##    step-jump.  The capture says which recorder made it -- rr's trace in
##    `rr/`, TTD's `ttd-trace-manifest.json` -- the same evidence the
##    backend-manager routes a folder to the replay worker on.  A TTD capture
##    and an rr capture of a C binary are asserted by the same rule; the C one
##    used to be registered as a wasm recording (`c-wasm-unknown-vm`), because
##    `ct import` calls any folder holding a `trace.ct` a db-kind container.
##
## The control arms -- a compiled `.nim` through `ct-mcr`, and an imported
## capture with no rr or TTD trace -- must keep `nim-native-unknown-mcr`, so
## a fix cannot pass by moving every Nim recording to another cell.
##
## ## How the recorders are simulated
##
## The real `ct` and `db-backend-record` run unchanged; only the recorders
## they spawn are replaced, through the overrides `paths.nim` consults first
## (`CODETRACER_NIM_EXE_PATH`, `CODETRACER_CT_MCR_PATH`).  The replacements
## are shell scripts that write a container produced in this process by the
## pinned writer (`codetracer-trace-format-nim`, the library the recorders
## link), at the path `db-backend-record` asked for.  A captured folder for
## `ct import` is built the same way, beside an `rr/` directory or a TTD
## manifest, and zipped with `ct`'s own store-only writer.  Every run gets a
## scratch `CODETRACER_HOME`, whose `data/trace_index.db` is the index read
## back, and a `PATH` holding nothing, so no installed recorder can stand in.
##
## Mocking justification (workspace policy on mock objects): the stand-in
## recorders replace processes this lane cannot run (the codetracer Nim
## fork's VM tracer, `ct-mcr`, rr).  What is asserted -- the cell `ct`
## registers -- is decided entirely by `ct` and `db-backend-record` from the
## selector and the folder they are given, and the containers are real ones
## from the pinned writer.
##
## Prerequisite: the built `ct` and `db-backend-record` (`just build-once`),
## or `CODETRACER_E2E_CT_PATH`.  A missing binary fails the suite.
##
## Compile and run:
##   nim c -r src/tests/cli/record_registered_axes_test.nim

import std/[os, osproc, strutils, unittest]
import results
when NimMajor >= 2:
  import ../../db_connector/db_sqlite
else:
  import impure/db_sqlite
from codetracer_trace_writer/multi_stream_writer import
  initMultiStreamWriter, registerPath, registerStep, close, closeCtfs
import ../../common/target_axes
import ../../common/lang
import ../../ct/utilities/zip

const
  RunTimeoutSeconds = 120
    ## Every run here records or imports a one-step container; this bounds
    ## a regression that hangs, so it cannot wedge the lane.

  ClearedOverrides = [
    # The recorder overrides `paths.nim` consults, cleared so the runs see
    # only the stand-ins this file sets.
    "CODETRACER_NIM_EXE_PATH", "CODETRACER_CT_MCR_CMD",
    "CODETRACER_CT_MCR_PATH", "CODETRACER_NATIVE_SERVER_RECORDER_PATH",
    "CT_NATIVE_REPLAY_PATH",
  ]

proc repoRoot(): string =
  ## ``<repo>/src/tests/cli`` -> ``<repo>``
  currentSourcePath.parentDir.parentDir.parentDir.parentDir

proc ctBinary(): string =
  ## The binary the CLI smoke lane and `record_missing_recorder_test.nim`
  ## run, so the suites cannot disagree about what "the ct binary" means.
  result = getEnv("CODETRACER_E2E_CT_PATH", "")
  if result.len > 0:
    return
  let buildDir = getEnv("CODETRACER_BUILD_DIR",
    repoRoot() / "src" / "build-debug-repro")
  result = buildDir / "bin" / "ct"

proc requireTool(name: string): string =
  ## The absolute path of a host tool the stand-in recorders call.  They run
  ## with an empty `PATH`, and `/bin/<tool>` does not exist on every host
  ## (NixOS), so the path is resolved here, where `PATH` is intact.
  result = findExe(name)
  doAssert result.len > 0, "fixture: `" & name & "` is not on PATH"

proc writeContainer(path, program: string; sources: seq[string]) =
  ## A CTFS container from the pinned writer whose `meta.dat` names
  ## `program` and whose interned paths -- what `ct` reads as the recording's
  ## captured sources -- are `sources`.
  var w = initMultiStreamWriter(path, program).get()
  var firstPathId = 0'u64
  for i, source in sources:
    let pathId = w.registerPath(source).get()
    if i == 0:
      firstPathId = pathId
  w.registerStep(firstPathId, 1'u64, []).get()
  w.close().get()
  w.closeCtfs().get()

proc writeExecutable(path, body: string) =
  writeFile(path, body)
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})

proc writeStandInNim(dir, container: string): string =
  ## A stand-in for the Nim compiler, both of the ways `recordNim` runs it:
  ##
  ## * ``nim e --trace:<out> <script>`` -- the VM tracer writes the
  ##   recording to ``<out>``: the stand-in copies ``container`` there.
  ## * ``nim c ... --nimcache:<dir> -o:<binary> <program>`` -- the compile
  ##   step of the ``.nim`` flow: the stand-in creates the nimcache and an
  ##   executable ``<binary>`` for ``ct-mcr`` to be handed.
  ##
  ## Anything else (a version probe) answers like a compiler and succeeds.
  result = dir / "stand-in-nim"
  let cp = requireTool("cp")
  let mkdir = requireTool("mkdir")
  let chmod = requireTool("chmod")
  writeExecutable(result, "#!/bin/sh\n" &
    "case \"$1\" in\n" &
    "  e)\n" &
    "    out=\"\"\n" &
    "    for arg in \"$@\"; do\n" &
    "      case \"$arg\" in --trace:*) out=\"${arg#--trace:}\" ;; esac\n" &
    "    done\n" &
    "    [ -n \"$out\" ] || exit 65\n" &
    "    " & quoteShell(cp) & " " & quoteShell(container) & " \"$out\" || exit 66\n" &
    "    ;;\n" &
    "  c)\n" &
    "    bin=\"\"; cache=\"\"\n" &
    "    for arg in \"$@\"; do\n" &
    "      case \"$arg\" in\n" &
    "        -o:*) bin=\"${arg#-o:}\" ;;\n" &
    "        --nimcache:*) cache=\"${arg#--nimcache:}\" ;;\n" &
    "      esac\n" &
    "    done\n" &
    "    [ -n \"$bin\" ] && [ -n \"$cache\" ] || exit 67\n" &
    "    " & quoteShell(mkdir) & " -p \"$cache\" || exit 68\n" &
    "    printf '#!/bin/sh\\nexit 0\\n' > \"$bin\" || exit 69\n" &
    "    " & quoteShell(chmod) & " +x \"$bin\" || exit 70\n" &
    "    ;;\n" &
    "  *)\n" &
    "    echo 'Nim Compiler Version 2.2.8 [test stand-in]'\n" &
    "    ;;\n" &
    "esac\n")

proc writeStandInCtMcr(dir, container: string): string =
  ## A stand-in for ``ct-mcr record -o <out> -- <binary>``: copies
  ## ``container`` to ``<out>``, as MCR writes its container there.
  result = dir / "stand-in-ct-mcr"
  let cp = requireTool("cp")
  writeExecutable(result, "#!/bin/sh\n" &
    "[ \"$1\" = \"record\" ] || { echo 'ct-mcr [test stand-in]'; exit 0; }\n" &
    "out=\"\"\n" &
    "while [ $# -gt 0 ]; do\n" &
    "  if [ \"$1\" = \"-o\" ]; then out=\"$2\"; fi\n" &
    "  shift\n" &
    "done\n" &
    "[ -n \"$out\" ] || exit 65\n" &
    quoteShell(cp) & " " & quoteShell(container) & " \"$out\" || exit 66\n")

proc runCt(ct, home, emptyDir: string; args: seq[string];
           setVars: seq[(string, string)] = @[]):
    tuple[output: string, exitCode: int] =
  ## Run the real `ct` with a scratch `CODETRACER_HOME`, the recorder
  ## overrides cleared (then ``setVars`` applied) and an empty `PATH`.  `env`
  ## does the clearing, so the scrubbed `PATH` applies to `ct` only and not
  ## to `timeout` (`record_missing_recorder_test.nim` explains the trap).
  var cmd = "timeout " & $RunTimeoutSeconds & " env"
  for name in ClearedOverrides:
    cmd.add(" -u " & name)
  for (name, value) in setVars:
    cmd.add(" " & name & "=" & quoteShell(value))
  cmd.add(" CODETRACER_HOME=" & quoteShell(home))
  cmd.add(" PATH=" & quoteShell(emptyDir))
  cmd.add(" " & quoteShell(ct))
  for arg in args:
    cmd.add(" " & quoteShell(arg))
  cmd.add(" 2>&1")
  execCmdEx(cmd)

proc registeredCells(home: string): seq[string] =
  ## Every `recordings.lang` value in the trace index of ``home``
  ## (``$CODETRACER_HOME/data/trace_index.db``).  Each home here receives
  ## one recording, so the run under test is the only row.
  let db = home / "data" / "trace_index.db"
  if not fileExists(db):
    return @[]
  let conn = open(db, "", "", "")
  defer: conn.close()
  for row in conn.fastRows(sql"SELECT lang FROM recordings"):
    result.add(row[0])

type
  CaptureRecorder = enum
    ## Which recorder's trace sits beside the `trace.ct` of a captured folder.
    crNone   ## none: the folder holds the container alone (an MCR recording)
    crRr     ## rr's trace directory, `rr/`
    crTtd    ## TTD's `ttd-trace-manifest.json`

proc writeCapture(dir: string; recorder: CaptureRecorder;
                  sourceName: string): string =
  ## A folder shaped like a native capture of a compiled program, zipped
  ## the way `ct import` takes it.  ``sourceName`` picks the program's
  ## language: `main.nim` (a Nim binary, whose capture holds the nimcache's
  ## generated `@mmain.nim.c`) or `main.c`.
  let folder = dir / "capture"
  createDir(folder)
  let sources = dir / "src"
  createDir(sources / "nimcache")
  var captured: seq[string]
  if sourceName.endsWith(".nim"):
    captured.add(sources / "nimcache" / "@mmain.nim.c")
  captured.add(sources / sourceName)
  for path in captured:
    writeFile(path, "/* captured source */\n")
  # The recorded program is the BINARY, which names no language: the
  # captured sources decide it, as they do for a real capture.
  writeContainer(folder / "trace.ct", sources / "main", captured)
  case recorder
  of crNone:
    discard
  of crRr:
    createDir(folder / "rr")
    writeFile(folder / "rr" / "version", "85\n")
  of crTtd:
    writeFile(folder / "ttd-trace-manifest.json", "{}\n")
  result = dir / "capture.zip"
  writeStoredZip(folder, result)

suite "the cell ct registers names the recorder that made the recording":

  let ct = ctBinary()
  let scratch = getTempDir() / ("ct-registered-axes-test-" & $getCurrentProcessId())
  let emptyDir = scratch / "empty-path"
  removeDir(scratch)
  createDir(emptyDir)

  test "the ct binary under test exists":
    # A missing binary would turn every assertion below into a check of an
    # empty string, so it is checked once and loudly.
    if not fileExists(ct):
      echo "ERROR: no ct binary at ", ct
      echo "  build it with `just build-once`, or set CODETRACER_E2E_CT_PATH."
    check fileExists(ct)

  test "ct record of a .nims registers the Nim VM recording it made":
    require fileExists(ct)
    let dir = scratch / "nims"
    createDir(dir)
    let script = dir / "hello.nims"
    writeFile(script, "echo \"hello from nimscript\"\n")
    let container = dir / "vm-recording.ct"
    writeContainer(container, script, @[script])
    let nim = writeStandInNim(dir, container)
    let home = dir / "home"
    createDir(home)

    let (output, exitCode) = runCt(ct, home, emptyDir,
      @["record", "-o", dir / "out", script],
      setVars = @[("CODETRACER_NIM_EXE_PATH", nim)])
    checkpoint("ct output:\n" & output)
    check exitCode == 0

    let cells = registeredCells(home)
    checkpoint("registered cells: " & $cells)
    check cells == @["nim-nimvm-unknown-instrumented"]
    var axes: TargetAxes
    if cells.len == 1 and parseAxesToken(cells[0], axes):
      check axes.targetIsa == tiNimVm
      check axes.approach == raInstrumentedRuntime
      # The VM writes the trace itself: a materialized recording.
      check materializedReplayFor(axes.language, axes.approach)

  test "control: ct record of a compiled .nim keeps the ct-mcr cell":
    require fileExists(ct)
    let dir = scratch / "nim"
    createDir(dir)
    let program = dir / "main.nim"
    writeFile(program, "echo \"hello from nim\"\n")
    let container = dir / "mcr-recording.ct"
    writeContainer(container, dir / "out" / "main", @[program])
    let nim = writeStandInNim(dir, container)
    let ctMcr = writeStandInCtMcr(dir, container)
    let home = dir / "home"
    createDir(home)

    let (output, exitCode) = runCt(ct, home, emptyDir,
      @["record", "-o", dir / "out", program],
      setVars = @[("CODETRACER_NIM_EXE_PATH", nim),
                  ("CODETRACER_CT_MCR_PATH", ctMcr)])
    checkpoint("ct output:\n" & output)
    check exitCode == 0
    let cells = registeredCells(home)
    checkpoint("registered cells: " & $cells)
    check cells == @["nim-native-unknown-mcr"]

  test "ct import of an rr capture of a Nim binary registers approach rr":
    require fileExists(ct)
    let dir = scratch / "import-nim-rr"
    createDir(dir)
    let zipPath = writeCapture(dir, crRr, "main.nim")
    let home = dir / "home"
    createDir(home)

    let (output, exitCode) = runCt(ct, home, emptyDir,
      @["import", zipPath, dir / "imported"])
    checkpoint("ct output:\n" & output)
    check exitCode == 0
    check "recorded with id" in output

    let cells = registeredCells(home)
    checkpoint("registered cells: " & $cells)
    check cells == @["nim-native-unknown-rr"]
    var axes: TargetAxes
    if cells.len == 1 and parseAxesToken(cells[0], axes):
      check axes.language == slNim
      check token(axes.approach) == "rr"
      # A native replay recording: the REPL and the step-jump take the
      # native path, whatever the language.
      check(not materializedReplayFor(axes.language, axes.approach))

  test "ct import of a TTD capture of a Nim binary registers approach ttd":
    require fileExists(ct)
    let dir = scratch / "import-nim-ttd"
    createDir(dir)
    let zipPath = writeCapture(dir, crTtd, "main.nim")
    let home = dir / "home"
    createDir(home)

    let (output, exitCode) = runCt(ct, home, emptyDir,
      @["import", zipPath, dir / "imported"])
    checkpoint("ct output:\n" & output)
    check exitCode == 0
    let cells = registeredCells(home)
    checkpoint("registered cells: " & $cells)
    check cells == @["nim-native-unknown-ttd"]
    var axes: TargetAxes
    if cells.len == 1 and parseAxesToken(cells[0], axes):
      check(not materializedReplayFor(axes.language, axes.approach))

  test "ct import of an rr capture of a C binary registers a native rr recording, not wasm":
    require fileExists(ct)
    let dir = scratch / "import-c-rr"
    createDir(dir)
    let zipPath = writeCapture(dir, crRr, "main.c")
    let home = dir / "home"
    createDir(home)

    let (output, exitCode) = runCt(ct, home, emptyDir,
      @["import", zipPath, dir / "imported"])
    checkpoint("ct output:\n" & output)
    check exitCode == 0
    let cells = registeredCells(home)
    checkpoint("registered cells: " & $cells)
    check cells == @["c-native-unknown-rr"]

  test "control: ct import of a capture with no rr or TTD trace keeps the language default":
    require fileExists(ct)
    let dir = scratch / "import-nim-container-only"
    createDir(dir)
    let zipPath = writeCapture(dir, crNone, "main.nim")
    let home = dir / "home"
    createDir(home)

    let (output, exitCode) = runCt(ct, home, emptyDir,
      @["import", zipPath, dir / "imported"])
    checkpoint("ct output:\n" & output)
    check exitCode == 0
    let cells = registeredCells(home)
    checkpoint("registered cells: " & $cells)
    check cells == @["nim-native-unknown-mcr"]

  removeDir(scratch)
