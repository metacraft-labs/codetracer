## ct_stages.nim — the CodeTracer pack's stages (`../pack/codetracer.pack.yaml`).
##
## A scenario's stage is the custom set-up code that runs before its steps
## (DemoVideoScript-Format §4.7): it records programs, writes projects and
## configuration, and decides how the front-end will be started. Everything
## here runs BEFORE the stage channel closes; nothing in it is reachable from
## a step.
##
## One implementation for every front-end. The terminal and GPUI bindings
## link this module; the desktop's binding (TypeScript) runs it as the
## `ct-scenario-stage` command (`ct_scenario_stage.nim`). What differs per
## front-end is only how the prepared launch is started, which each binding
## does itself from the `Launch` this module produces.
##
## State isolation: every run gets its own scratch root with its own
## `CODETRACER_HOME`, XDG homes and layout directory, so a scenario never
## reads or writes the user's CodeTracer state (codetracer `AGENTS.md`,
## "Tests never touch your real CodeTracer state").

import std/[algorithm, hashes, json, os, osproc, streams, strtabs, strutils, times, tables]

import ../../../frontend/tui/tests/fixtures/fixture_provider
import ../../../frontend/tui/tests/fixtures/plat65_nim_project
import ../../../frontend/viewmodel/host/native_nim_tracer
import ../../../frontend/headless_app/layout_model
import ../../../frontend/tui/tests/fixtures/[plat53_noir_project, plat55_noir_build,
                                            plat62_noir_circuit, plat63_verno_projects]
import ../../../frontend/viewmodel/tests/unit/build_fixtures/plat56_c_build
import results
from ../../../ct/trace/ctfs_sources import readCtfsMetaDat
from ../../../common/project_wasm_fixtures import echoLengthModule
from ../../../frontend/viewmodel/tests/unit/plugin_process_fixture import installPackage, packageManifest
from ../../../frontend/viewmodel/tests/unit/ct_lens_fixture import installLens, lensManifest
import ../../../tools/demo_request_session
import ../../../frontend/tui/tests/fixtures/visual_fixture
import ../../../ct/review_session
import ../../../frontend/tui/tests/fixtures/native_recording

export fixture_provider

type
  Launch* = object
    ## What the front-end is started on, prepared by the stage.
    recording*: string      ## a recording folder ("" for Edit mode)
    project*: string        ## a project folder to edit ("" for a replay)
    file*: string           ## a file to open in Edit mode
    workDir*: string        ## the front-end's working directory
    width*, height*: int    ## the window, in the front-end's own unit
    tick*: int              ## -1: at the recording's entry
    keymap*: string         ## the base keymap ("" for the product default)
    review*: string         ## a review dataset (`ct review <PATH>`), or ""
    flags*: seq[string]     ## extra command-line options (`front-end-options`)
    welcome*: bool          ## start on the welcome screen (nothing open)
    fromInside*: bool       ## Edit mode started as `ct edit .` from the project folder
    extra*: seq[string]     ## more recordings the front-end knows of (its recent traces)
    env*: OrderedTable[string, string]

  StageState* = ref object
    root*: string           ## this run's scratch root
    launch*: Launch
    stagesRun*: seq[string]

proc repo*(): string = fixture_provider.repoRoot()

proc newStageState*(root = ""): StageState =
  ## A fresh, isolated state root for one run.
  let base =
    if root.len > 0: root
    else: getTempDir() / ("ct-scenario-" & $getCurrentProcessId() & "-" &
                          $int(epochTime() * 1000))
  createDir(base)
  result = StageState(root: base)
  result.launch.width = 0
  result.launch.height = 0
  result.launch.tick = -1
  result.launch.workDir = repo()
  let home = base / "ct-home"
  createDir(home)
  # The marker the product's own state guards look for: a CODETRACER_HOME a
  # test made, never a user's.
  writeFile(home / ".codetracer-test-home", "")
  for (k, v) in [("CODETRACER_HOME", home),
                 ("XDG_STATE_HOME", base / "state"),
                 ("XDG_DATA_HOME", base / "data"),
                 ("XDG_CONFIG_HOME", base / "config"),
                 ("CODETRACER_TUI_LAYOUT_DIR", base / "layout")]:
    createDir(v)
    result.launch.env[k] = v

proc configDir*(s: StageState): string =
  ## The product's configuration directory for this run
  ## (`ct_home.ctConfigDir`: `$CODETRACER_HOME/config`).
  s.launch.env["CODETRACER_HOME"] / "config"

proc argInt(args: JsonNode; key: string; default: int): int =
  if args.isNil or not args.hasKey(key): default
  else: args[key].getInt(default)

proc argStr(args: JsonNode; key: string; default = ""): string =
  if args.isNil or not args.hasKey(key): default
  else: args[key].getStr(default)

proc resolveProgram(program: string): string =
  ## A program named by the scenario: a path under the repository's
  ## `test-programs/`, or one relative to the repository.
  if program.isAbsolute: return program
  let r = repo()
  if fileExists(r / "test-programs" / program) or dirExists(r / "test-programs" / program):
    return "test-programs" / program
  program

proc recordingIncompleteMarker*(dest: string): string =
  ## Beside a cached recording while `ct record` is writing it, and removed
  ## once the recording is whole (`ctRecord`). A cache entry with the marker
  ## present is absent: a later run records again.
  dest & ".incomplete"

proc recordedTraceIn(dir: string): string =
  ## The recording `ct record -o dir` made: `dir` itself, or a folder in it.
  if isUsableTraceDir(dir):
    return dir
  for kind, path in walkDir(dir):
    if kind == pcDir and isUsableTraceDir(path):
      return path
  ""

proc staleRecordedProgram*(program: string): bool =
  ## A recorded program path a replay cannot load: one under a `.partial`
  ## staging folder (the stage once recorded there and renamed the folder
  ## into place, so the recording named a path that no longer existed), or
  ## an absolute path that is gone. An MCR recording of a compiled program
  ## loads its binary from this path; "" (nothing recorded) is not stale.
  if program.len == 0: return false
  if ".partial" & $DirSep in program or program.endsWith(".partial"): return true
  program.isAbsolute and not fileExists(program)

proc recordedProgramOf(dest: string): string =
  ## The program the `.ct` container in `dest` (or one level down) records,
  ## or "" when there is none to read.
  var dirs = @[dest]
  for kind, path in walkDir(dest):
    if kind == pcDir: dirs.add path
  for d in dirs:
    for kind, path in walkDir(d):
      if kind in {pcFile, pcLinkToFile} and path.endsWith(".ct"):
        try: return readCtfsMetaDat(path).program
        except CatchableError: return ""
  ""

proc underStaging(path: string): bool =
  ## A path inside a `.partial` staging folder, or that folder itself.
  ".partial" & $DirSep in path or path.endsWith(".partial")

proc staleRecordedPaths*(dest: string): bool =
  ## Whether the `trace_db_metadata.json` of the recording in `dest` (or one
  ## level down), which an rr or db-backend recording carries, names a folder
  ## the replay cannot use: its `outputFolder`, `program` or a source folder
  ## under a `.partial` staging folder, or an `outputFolder` or absolute
  ## `program` that is gone. An rr entry made before the stage recorded in
  ## place says `outputFolder: <dest>.partial`, and its Nim program's C was
  ## generated outside it, so no View Generated C Source could find it. A
  ## missing source folder alone is not stale: a source folder names the
  ## sources the program was compiled from, which may be elsewhere. No
  ## metadata, or metadata that does not parse, is not stale either: the
  ## `.ct` container's own program is checked by `staleRecordedProgram`.
  var dirs = @[dest]
  for kind, path in walkDir(dest):
    if kind == pcDir: dirs.add path
  for d in dirs:
    let meta = d / "trace_db_metadata.json"
    if not fileExists(meta): continue
    var j: JsonNode
    try: j = parseFile(meta)
    except CatchableError: return false
    if j.kind != JObject: return false
    let output = j{"outputFolder"}.getStr("")
    let program = j{"program"}.getStr("")
    if output.len > 0 and (underStaging(output) or
                           (output.isAbsolute and not dirExists(output))):
      return true
    if program.len > 0 and (underStaging(program) or
                            (program.isAbsolute and not fileExists(program))):
      return true
    for f in j{"sourceFolders"}.getElems():
      if underStaging(f.getStr("")): return true
    return false
  false

proc isWholeCachedRecording*(dest: string): bool =
  ## A cache entry a run may replay: a recording `replay-server` can open,
  ## that this build's reader reads, that `ct record` finished writing, and
  ## whose recorded program and folders are still where the recording says
  ## (an entry from before the stage recorded in place names a `.partial`
  ## path, in its `.ct` container or its `trace_db_metadata.json`; it is
  ## recorded again, once).
  let recorded = recordedTraceIn(dest)
  recorded.len > 0 and cachedRecordingRefusal(recorded).len == 0 and
    not fileExists(recordingIncompleteMarker(dest)) and
    not staleRecordedProgram(recordedProgramOf(dest)) and
    not staleRecordedPaths(dest)

proc recordingProvenanceFile*(dest: string): string =
  ## Beside a cached recording: what it was recorded WITH (`recordingProvenance`).
  ## An entry whose provenance is missing or differs is absent, and is recorded
  ## again: a cache keyed by the program's name alone replayed a recording a
  ## recorder since replaced had made (the Solana scenario, 2026-11-24).
  dest & ".provenance"

proc contentKey(path: string): string =
  ## A file's bytes as a key: its length and a 64-bit hash of its contents.
  try:
    let data = readFile(path)
    $data.len & ":" & $hash(data)
  except CatchableError:
    "unreadable"

proc sourcesKey(program: string): string =
  ## The program's sources as a key: every file of its folder (or the file),
  ## by relative path and contents, leaving out what a build writes
  ## (`target/`, `build/`, `node_modules/`, VCS folders).
  if fileExists(program): return contentKey(program)
  if not dirExists(program): return "absent"
  var entries: seq[string] = @[]
  for path in walkDirRec(program, relative = true):
    let top = path.split(DirSep)[0]
    if top in ["target", "build", "node_modules", ".git", "nimcache"]: continue
    entries.add path & "=" & contentKey(program / path)
  entries.sort()
  $hash(entries.join("\n"))

proc recorderBinaries(): seq[string] =
  ## Every recorder `ct record` may pick: the ones the environment names
  ## (`CODETRACER_*_RECORDER_PATH`) and every `codetracer-*-recorder` on
  ## `PATH`, by path.
  for key, value in envPairs():
    if key.startsWith("CODETRACER_") and key.endsWith("_RECORDER_PATH") and
       value.len > 0:
      result.add key & "=" & value
  for dir in getEnv("PATH").split(PathSep):
    if dir.len == 0 or not dirExists(dir): continue
    for kind, path in walkDir(dir):
      let name = path.extractFilename
      if kind in {pcFile, pcLinkToFile} and name.startsWith("codetracer-") and
         name.endsWith("-recorder"):
        result.add name & "=" & path
  result.sort()

proc rrRecorder*(): string =
  ## The rr an rr recording is made with, found as ct-native-replay finds it
  ## (`load_rr_path` in codetracer-native-backend): `$CT_RR_EXE`, else the
  ## `rr` beside `ct-native-replay`, else the `rr` on PATH. "" when none.
  ##
  ## Part of an rr recording's provenance because the rr decides what the
  ## recording holds: only CodeTracer's rr writes the program's output
  ## (`rr/write_events.txt`, the Event Log's and the terminal's rows). A
  ## recording a stock rr made replays, with an empty Event Log, and stayed
  ## cached after the environment named CodeTracer's rr again.
  let given = getEnv("CT_RR_EXE")
  if given.len > 0: return given
  let replay = findExe("ct-native-replay")
  if replay.len > 0 and fileExists(replay.parentDir / "rr"):
    return replay.parentDir / "rr"
  findExe("rr")

proc recordersFor*(backend: string): seq[string] =
  ## The recorders a recording with `backend` may be made with
  ## (`recorderBinaries`), and for an rr recording the rr (`rrRecorder`).
  result = recorderBinaries()
  if backend == "rr":
    result.add "rr=" & rrRecorder()

proc recordingProvenance*(program, backend, lang: string; recorders: seq[string];
                          ct: string): string =
  ## What a recording of `program` depends on besides the program's name:
  ## its sources, `ct` (which picks and drives the recorder) and every
  ## recorder it may pick, each by path AND contents, and the backend and
  ## language asked for. A change to any of them is a different recording.
  var parts = @["program " & sourcesKey(program),
                "backend " & backend, "lang " & lang,
                "ct " & ct & " " & contentKey(ct)]
  for r in recorders:
    let path = r.split('=', 1)[^1]
    parts.add "recorder " & r & " " & contentKey(path)
  parts.join("\n") & "\n"

proc cachedProvenanceMatches*(dest, provenance: string): bool =
  ## Whether the entry in `dest` was recorded with `provenance`.
  let f = recordingProvenanceFile(dest)
  fileExists(f) and readFile(f) == provenance

proc ctRecord(s: StageState; program, backend, lang, dest: string; workDir = "";
              stylusTrace = ""; nimExe = ""): string =
  ## `ct record` of `program` into `dest` — the binary, subcommand and
  ## options a user records with (`--backend`, `--lang`) — and the recording
  ## it made. A missing recorder is a failed stage, named by `ct record`.
  ##
  ## `dest` is the fixture cache's entry, and the recording is made IN it,
  ## at the path it is replayed from. A recording names files inside its own
  ## folder by absolute path — an MCR trace its program binary, a Nim
  ## program's debug info the generated C in its `nimcache/`, beside which
  ## the `.c.map` source maps are read — so a recording made in a staging
  ## folder and renamed into place named a folder that was gone: the MCR
  ## replay refused the program ("PROVENANCE … refusing to place host-derived
  ## bytes for '<dest>.partial/<program>'"), and an rr replay of a Nim
  ## program found no source maps.
  ##
  ## Recorded straight into `dest` with nothing else, though, a recording the
  ## stage's time limit cut off (the backend's process tree is stopped) stayed
  ## there half written — a `.ct` without its folded `filemap.bin`, which the
  ## cache then handed to every later run ("PROVENANCE: ... the trace carries
  ## no filemap.bin", the Crystal sudoku scenarios once a loaded run timed out
  ## recording them). So the marker `<dest>.incomplete` is written before
  ## `ct record` starts and removed only once it exited 0 and left a
  ## recording; `isWholeCachedRecording` treats an entry with the marker as
  ## absent.
  let marker = recordingIncompleteMarker(dest)
  removeDir(dest)
  createDir(dest.parentDir)
  writeFile(marker, "ct record of " & program & " in progress\n")
  let ct = findCtBinary()
  if ct.len == 0: raise newException(IOError, "record-program: `ct` is not built")
  let cmd = (if nimExe.len > 0: "CODETRACER_NIM_EXE_PATH=" & quoteShell(nimExe) & " " else: "") &
            quoteShell(ct) & " record " &
            (if backend.len > 0: "--backend " & quoteShell(backend) & " " else: "") &
            (if lang.len > 0: "--lang " & quoteShell(lang) & " " else: "") &
            (if stylusTrace.len > 0: "--stylus-trace " & quoteShell(stylusTrace) & " " else: "") &
            "-o " & quoteShell(dest) & " " & quoteShell(program)
  let (output, code) = execCmdEx(cmd, workingDir = workDir)
  if code != 0:
    removeDir(dest)
    raise newException(IOError, "record-program " & program & ": `ct record` exited " &
                       $code & "\n" & output)
  let recorded = recordedTraceIn(dest)
  if recorded.len == 0:
    removeDir(dest)
    raise newException(IOError, "record-program " & program & ": no recording in " & dest)
  # Last: the entry is whole from here on.
  removeFile(marker)
  recorded

proc buildSbf(crate: string): string =
  ## A Solana program crate compiled to SBF the way its author builds it
  ## (`cargo build-sbf`, which the Solana recorder's documentation expects),
  ## and the program `ct record` then records: the UNSTRIPPED ELF under
  ## `target/sbpf-solana-solana/release/`. The `target/deploy/` copy that
  ## `cargo build-sbf` advertises for deployment has had `llvm-objcopy
  ## --strip-all` run over it — same code, no DWARF — and a recording of it
  ## maps every step to line 1 of `main`: no calls, no source.
  let (output, code) = execCmdEx("cargo build-sbf", workingDir = crate)
  if code != 0:
    raise newException(IOError, "record-program " & crate &
                       ": `cargo build-sbf` exited " & $code & "\n" & output)
  for dir in [crate / "target" / "sbpf-solana-solana" / "release",
              crate / "target" / "deploy"]:
    for kind, path in walkDir(dir):
      if kind in {pcFile, pcLinkToFile} and path.endsWith(".so"): return path
  raise newException(IOError, "record-program " & crate & ": `cargo build-sbf` made no .so")

proc buildPolkavmGuest(crate: string): string =
  ## A PolkaVM guest crate built the way a guest program is: for the target
  ## JSON beside its Cargo.toml (`riscv32emac-unknown-none-polkavm.json`),
  ## with `core` and `alloc` built from source (`-Zbuild-std`, which needs
  ## `RUSTC_BOOTSTRAP` on a stable toolchain; the dev shell's cargo also
  ## wants `-Zjson-target-spec` for a target given as a JSON file), and the
  ## RISC-V ELF it made.
  ## The PolkaVM recorder links that ELF itself, keeping its line table, so
  ## the recording steps through the guest's source.
  const triple = "riscv32emac-unknown-none-polkavm"
  let (output, code) = execCmdEx(
    "env RUSTC_BOOTSTRAP=1 cargo build --release -Zbuild-std=core,alloc -Zjson-target-spec --target " &
      quoteShell(crate / (triple & ".json")),
    workingDir = crate)
  if code != 0:
    raise newException(IOError, "record-program " & crate &
                       ": building the PolkaVM guest exited " & $code & "\n" & output)
  for kind, path in walkDir(crate / "target" / triple / "release"):
    if kind in {pcFile, pcLinkToFile} and path.endsWith(".elf"): return path
  raise newException(IOError, "record-program " & crate & ": the guest build made no .elf")

proc stylusContractWasm*(cargoMessages: string): string =
  ## The contract module among the artifacts a `cargo build
  ## --message-format=json` reported: the `.wasm` of the crate's `cdylib`
  ## target, the one that exports `user_entrypoint`. "" when there is none.
  ##
  ## A Stylus crate also has a `bin` target (the SDK template's
  ## `export-abi` main, `src/main.rs`), whose `.wasm` lands in the same
  ## folder and exports `main` and no entrypoint. Taking "the first `.wasm`
  ## in the folder" took whichever the file system listed first: on one CI
  ## runner that was the bin, and the recorder, asked to call an entrypoint
  ## the module does not have, died (exit 139) on a nil function.
  for line in cargoMessages.splitLines:
    if not line.startsWith("{"): continue
    let msg = try: parseJson(line) except JsonParsingError: continue
    if msg{"reason"}.getStr != "compiler-artifact": continue
    var cdylib = false
    for kind in msg{"target", "kind"}.getElems:
      if kind.getStr == "cdylib": cdylib = true
    if not cdylib: continue
    for f in msg{"filenames"}.getElems:
      if f.getStr.endsWith(".wasm"): return f.getStr
  ""

proc buildStylusWasm(crate: string): string =
  ## A Stylus contract crate built as `ct arb deploy` builds it for
  ## debugging (`cargo build --target wasm32-unknown-unknown`, with DWARF),
  ## and the contract module that build made (`stylusContractWasm`).
  let (output, code) = execCmdEx(
    "cargo build --target wasm32-unknown-unknown --message-format=json-render-diagnostics",
    workingDir = crate)
  if code != 0:
    raise newException(IOError, "record-program " & crate &
                       ": `cargo build --target wasm32-unknown-unknown` exited " & $code & "\n" & output)
  result = stylusContractWasm(output)
  if result.len == 0:
    raise newException(IOError, "record-program " & crate &
                       ": the build made no cdylib .wasm (the contract module)")

proc stockNim(): string =
  ## The stock Nim compiler (not CodeTracer's fork; its C carries `#line`
  ## directives, not source maps): `GENC_STOCK_NIM`, which the dev shell sets
  ## to nixpkgs' `nim` at the flake's pin (`nix/shells/ci-base.nix`). Never
  ## whatever `nim` a host happens to have: "" when it is not set.
  let given = getEnv("GENC_STOCK_NIM")
  if given.len > 0 and fileExists(given): given else: ""

proc recordProgram*(s: StageState; program, backend: string; lang = "";
                    stylusTrace = ""; nim = ""): string =
  ## A recording of `program`, through the fixture corpus: a cached recording
  ## when this build can read one made from the same sources, else `ct record`
  ## — the binary and subcommand a user records with. A missing recorder is a
  ## failed stage, named; never a scenario that silently passes.
  ##
  ## `lang` is `ct record
  ## --lang`, for a target only the user's word identifies (a PolkaVM or
  ## Solana program). `stylusTrace` (a file in the program's folder) is a
  ## Stylus transaction's EVM trace (`ct record --stylus-trace`): the
  ## program, a contract crate, is built to WebAssembly and replayed against
  ## it.
  let rel = resolveProgram(program)
  var name = rel.replace("test-programs/", "").replace("/", "_").replace(".", "_")
  if backend.len > 0: name.add "_" & backend
  if lang.len > 0: name.add "_" & lang
  if stylusTrace.len > 0: name.add "_stylus"
  var nimExe = ""
  if nim == "stock":
    nimExe = stockNim()
    if nimExe.len == 0:
      raise newException(IOError, "record-program " & program & ": `nim: stock` needs GENC_STOCK_NIM, " &
                         "the pinned stock Nim the dev shell exports (nix/shells/ci-base.nix); it is " &
                         (if getEnv("GENC_STOCK_NIM").len > 0: "set to a path that does not exist: " &
                            getEnv("GENC_STOCK_NIM") else: "not set"))
    name.add "_stocknim"
  elif nim.len > 0:
    raise newException(ValueError, "record-program: nim is `stock` or absent, not '" & nim & "'")
  var spec: FixtureSpec
  var declared = false
  for d in DeclaredFixtures:
    if d.program == rel or d.name == program:
      spec = d
      declared = true
  if not declared:
    if rel.endsWith(".py"):
      spec = pythonScriptSpec(name, rel)
    else:
      spec = FixtureSpec(name: name, program: rel,
                         recorder: "the recorder `ct record` selects for " & rel,
                         probe: FixtureProbe(kind: pkNargo),
                         buildHint: "build the recorder for this language",
                         blockedOn: "")
      let full = if rel.isAbsolute: rel else: repo() / rel
      let noir = rel.endsWith(".nr") or fileExists(full / "Nargo.toml")
      if not noir or lang.len > 0:
        # Not a Noir project: there is no probe for this recorder, so record
        # directly and let `ct record` name what is missing.
        let dest = fixtureCacheRoot(repo()) / (name & "-scenario")
        let provenance = recordingProvenance(full, backend, lang & nimExe,
                                             recordersFor(backend), findCtBinary())
        if isWholeCachedRecording(dest) and cachedProvenanceMatches(dest, provenance):
          return recordedTraceIn(dest)
        removeFile(recordingProvenanceFile(dest))
        # A Solana crate is compiled to SBF, and a PolkaVM guest crate to its
        # RISC-V ELF, first: `ct record` records the compiled program.
        let recorded =
          if stylusTrace.len > 0:
            s.ctRecord(buildStylusWasm(full), backend, lang, dest,
                       stylusTrace = full / stylusTrace)
          else:
            let target =
              if lang == "solana" and fileExists(full / "Cargo.toml"): buildSbf(full)
              elif lang == "polkavm" and fileExists(full / "Cargo.toml"): buildPolkavmGuest(full)
              else: full
            s.ctRecord(target, backend, lang, dest, nimExe = nimExe)
        writeFile(recordingProvenanceFile(dest), provenance)
        return recorded
  let resolved = resolveFixture(spec)
  if resolved.outcome != foRecorded:
    raise newException(IOError, "record-program: " &
                       missingPrereqMessage(spec, resolved.detail))
  resolved.tracePath

proc nimProject*(s: StageState; program = ""; staticLine = 0; folder = "";
                 file = "") =
  ## The Nim compile-time tracing project (`plat65_nim_project`), written into
  ## this run's root, and a trace of its `static:` block made by the product's
  ## own route (`NativeNimTracer`, as `Ctrl+K T S` makes it). The window opens
  ## on that trace, in the project folder, so it shows `tracing.nim` with the
  ## macro call and every later trace opens beside it.
  ##
  ## `program` (a path under `test-programs/`) puts that program in the
  ## project instead, under its own file name, and `staticLine` is the first
  ## statement of the `static:` block the starting trace is made of.
  ##
  ## `folder` (a directory under `test-programs/`, or absolute) is a whole
  ## Nim package instead — its `.nimble` file, `nim.cfg`, `src/` and `tests/`
  ## — copied into a folder named after its `.nimble` file; `file` (relative
  ## to the package) is the source whose static block at `staticLine` is
  ## traced. The language server runs in the package root
  ## (`CODETRACER_NIM_LS_CWD`), where the package's `nim.cfg` paths hold.
  let missing = plat65_nim_project.missingPrereq()
  if missing.len > 0:
    raise newException(IOError, "nim-project: prerequisite missing: " & missing)
  if program.len > 0 and folder.len > 0:
    raise newException(ValueError, "nim-project: give `program` or `folder`, not both")
  if (program.len > 0 or folder.len > 0) and staticLine <= 0:
    raise newException(ValueError, "nim-project: `program` and `folder` need " &
                       "`static-line`, the first statement of the static block to trace")
  if folder.len > 0 and file.len == 0:
    raise newException(ValueError, "nim-project: `folder` needs `file`, the " &
                       "source (relative to the package) whose static block is traced")
  var root = s.root / "nim-project"
  var source = root / "tracing.nim"
  var line = StaticLines.a
  if folder.len > 0:
    let package = if folder.isAbsolute: folder else: repo() / "test-programs" / folder
    if not dirExists(package):
      raise newException(IOError, "nim-project: no package at " & package)
    var name = package.lastPathPart
    for kind, entry in walkDir(package, relative = true):
      if kind in {pcFile, pcLinkToFile} and entry.endsWith(".nimble"):
        name = entry.splitFile.name
        break
    root = s.root / name
    removeDir(root)
    copyDir(package, root)
    source = root / file
    if not fileExists(source):
      raise newException(IOError, "nim-project: no " & file & " in " & package)
    line = staticLine
    s.launch.env["CODETRACER_NIM_LS_CWD"] = root
  else:
    removeDir(root)
    createDir(root)
    if program.len > 0:
      let full = repo() / "test-programs" / program
      if not fileExists(full):
        raise newException(IOError, "nim-project: no program at " & full)
      source = root / full.extractFilename
      copyFile(full, source)
      line = staticLine
    else:
      writeFile(source, TracingNim)
    writeFile(root / "build.nims", BuildNims)
  let folder = s.root / "nim-start"
  removeDir(folder)
  const StateVar = "CODETRACER_TUI_LAYOUT_DIR"
  let saved = getEnv(StateVar)
  let state = s.root / "nim-tracer-state"
  putEnv(StateVar, state)
  try:
    let t = newNativeNimTracer()
    let path = source
    discard t.startNimTrace(NimTraceRequest(action: ntaStaticBlock, path: path,
                                            line: line, column: 3),
                            readFile(path).splitLines())
    while t.vm.running:
      if not t.pollNimTrace():
        sleep(50)
    if t.vm.phase != ntpDone:
      raise newException(IOError, "nim-project: tracing the static block: " & t.vm.message)
    moveDir(t.vm.tracePath, folder)
  finally:
    if saved.len > 0: putEnv(StateVar, saved) else: delEnv(StateVar)
    removeDir(state)
  s.launch.recording = folder
  s.launch.workDir = root
  s.launch.project = root

proc plantConfig*(s: StageState; file, content: string) =
  ## A file in the product's configuration directory, before the front-end
  ## starts (keybindings.json, a layout, settings).
  if file.contains("..") or file.isAbsolute:
    raise newException(ValueError, "plant-config: '" & file &
                       "' is not a name inside the configuration directory")
  let path = s.configDir / file
  createDir(path.parentDir)
  writeFile(path, content)

# --- terminal ---------------------------------------------------------------

proc pluginPackage*(s: StageState; package, capturesInputPlugin: string; settings: JsonNode) =
  ## A plugin package built with the plugin SDK: `acme-tools` (the test
  ## package, `viewmodel/tests/unit/plugin_packages/acme-tools`) or `ct-lens`
  ## (the shipped `src/plugins/ct-lens`), installed as a
  ## component the way `ct install` lays one out, under this run's own
  ## components root; installed is not granted: consent is the user's, in the
  ## scenario. `captures-window-input` names a plugin of the package whose
  ## manifest asks to capture the window's input; `settings` is the user's
  ## plugin settings document (`plugin-settings.json`).
  let package = if package.len == 0: "acme-tools" else: package
  if package notin ["acme-tools", "ct-lens"]:
    raise newException(ValueError, "plugin-package: acme-tools or ct-lens, not '" & package & "'")
  let components = s.root / "components"
  createDir(components)
  var manifest = ""
  if capturesInputPlugin.len > 0:
    var doc = if package == "ct-lens": lensManifest() else: packageManifest()
    var found = false
    for p in doc["plugins"]:
      if p{"id"}.getStr == capturesInputPlugin or
          p{"id"}.getStr.endsWith("." & capturesInputPlugin):
        p["capturesWindowInput"] = %*{"reason": "a modal layer"}
        found = true
    if not found:
      raise newException(ValueError, "plugin-package: " & package & " has no plugin '" &
                         capturesInputPlugin & "'")
    manifest = $doc
  if package == "ct-lens": discard installLens(components, manifest)
  else: discard installPackage(components, manifest)
  let userRoot = s.root / "user-root"
  createDir(userRoot)
  if settings != nil and settings.kind == JObject:
    writeFile(userRoot / "plugin-settings.json", $settings)
  s.launch.env["CODETRACER_COMPONENTS_ROOT"] = components
  s.launch.env["CODETRACER_USER_ROOT"] = userRoot

proc projectFixtureBytes(name: string): string =
  ## The generated project files `write-project` can write by name.
  ## `echo-length-wasm`: the executable visualiser module the project
  ## definitions suites plant as `.codetracer/visualisers.wasm`
  ## (`common/project_wasm_fixtures.echoLengthModule`).
  case name
  of "echo-length-wasm": echoLengthModule()
  else:
    raise newException(ValueError, "write-project: no generated file '" & name & "'")

proc writeProject*(s: StageState; files: JsonNode) =
  ## A project folder written from `files` (relative path -> content) into
  ## this run's root. It becomes the folder the next `open-project` (with
  ## `folder: $project`) edits, and the working directory of the next
  ## `open-recording`, so a replay started there edits it on Ctrl+F5.
  let root = s.root / "project"
  createDir(root)
  if files != nil and files.kind == JObject:
    for rel, content in files:
      if rel.contains("..") or rel.isAbsolute:
        raise newException(ValueError, "write-project: '" & rel &
                           "' is not a path inside the project")
      let path = root / rel
      if rel.endsWith("/"):
        createDir(path)
      elif content.kind == JObject:
        # `{ fixture: <name> }`: a binary file the scenario cannot spell as
        # text, generated by the same code the suites use.
        createDir(path.parentDir)
        writeFile(path, projectFixtureBytes(content{"fixture"}.getStr))
      else:
        createDir(path.parentDir)
        writeFile(path, content.getStr)
  s.launch.project = root
  s.launch.workDir = root

proc fixtureProject*(s: StageState; name: string) =
  ## One of the repository's fixture projects (the ones its suites build
  ## with), written into this run's project folder; `write-project` may add
  ## files to it afterwards.
  var root = s.root / "project"
  createDir(root)
  proc put(rel, content: string) =
    createDir((root / rel).parentDir)
    writeFile(root / rel, content)
  case name
  of "c-build":
    # PLAT-56's C project: src/main.c fails to build, src/ok.c builds.
    put("src/main.c", Plat56MainC)
    put("src/ok.c", Plat56OkC)
  of "noir-build-errors":
    # PLAT-55's Noir crate whose `nargo compile` reports two type errors.
    put("Nargo.toml", Plat55NargoToml)
    put("src/main.nr", Plat55MainNr)
    put("src/util.nr", Plat55UtilNr)
  of "verno-type-error", "verno-counterexample":
    # PLAT-63's Verno packages with the replaying `verno` stand-in (the
    # recorded run of the real verifier; its header in
    # `plat63_verno_projects.nim` says why it stands in), first on PATH.
    let run = if name == "verno-type-error": writeTypeErrRun() else: writeCounterexampleRun()
    # the package keeps its own folder name: Verno names its findings'
    # files under it (`typeerr/src/main.nr`), and the window opens them
    # relative to the folder that holds the package
    removeDir(root)
    root = s.root / run.root.lastPathPart
    copyDir(run.root, root)
    copyDir(run.bin, s.root / "verno-bin")
    run.removeRun()
    for f in walkDirRec(s.root / "verno-bin"):
      if f.extractFilename == "verno":
        setFilePermissions(f, {fpUserRead, fpUserWrite, fpUserExec})
    s.launch.env["PATH"] = (s.root / "verno-bin") & ":" & getEnv("PATH")
  of "verno-run", "verno-held", "verno-proved":
    # pw8: PLAT-63's `typeerr` package under its own name (a finding's
    # location is spelled from the package's parent, `typeerr/src/main.nr`)
    # with the replaying `verno` first on PATH: `verno-held` leaves the
    # `hold` file that keeps a run in flight; `verno-proved` replays an empty
    # run that exits 0.
    let run = writeTypeErrRun()
    let pkg = s.root / "typeerr"
    removeDir(pkg)
    copyDir(run.root, pkg)
    copyDir(run.bin, s.root / "verno-bin")
    run.removeRun()
    let script = s.root / "verno-bin" / "verno"
    setFilePermissions(script, {fpUserRead, fpUserWrite, fpUserExec})
    if name == "verno-held":
      writeFile(s.root / "verno-bin" / "hold", "")
    if name == "verno-proved":
      writeFile(s.root / "verno-bin" / "recorded-output.txt", "")
      writeFile(script, readFile(script).replace("\nexit 1\n", "\nexit 0\n"))
    s.launch.env["PATH"] = (s.root / "verno-bin") & ":" & getEnv("PATH")
    s.launch.project = pkg
    s.launch.workDir = pkg
    return
  of "vcs-repo":
    # PLAT-47's git repository: a commit, then a modified, an added (staged)
    # and an untracked file (`scripts/plat47-vcs-fixture.sh`).
    removeDir(root)
    let (output, code) = execCmdEx("bash " &
      quoteShell(repo() / "scripts" / "plat47-vcs-fixture.sh") & " " & quoteShell(root))
    if code != 0:
      raise newException(IOError, "fixture-project vcs-repo: " & output)
  of "noir-constraints":
    # PLAT-62's Noir circuit, measured by `nargo info --json`.
    put("Nargo.toml", Plat62NargoToml)
    for (path, content) in Plat62Files: put(path, content)
  of "noir-tests":
    # PLAT-53's Noir crate with one passing and one failing test.
    put("Nargo.toml", Plat53NargoToml)
    put("src/main.nr", Plat53MainNr)
  else:
    raise newException(ValueError, "fixture-project: no fixture project '" & name & "'")
  s.launch.project = root
  s.launch.workDir = root

proc requestSession*(s: StageState) =
  ## The RS-M4 demo request session: a real `.ct` container with eight
  ## request spans over a recorded timeline, written by the canonical writer
  ## (`src/tools/demo_request_session`), as the recording to open.
  let folder = s.root / "request-session"
  removeDir(folder)
  createDir(folder)
  let written = writeDemoRequestSession(folder)
  if written.isErr:
    raise newException(IOError, "request-session: " & $written.error)
  s.launch.recording = folder

proc plantState*(s: StageState; file, content: string) =
  ## A file in the front-end's state directory (its saved layout, its keymap
  ## preference) before it starts.
  if file.contains("..") or file.isAbsolute:
    raise newException(ValueError, "plant-state: '" & file &
                       "' is not a name inside the state directory")
  let path = s.launch.env["CODETRACER_TUI_LAYOUT_DIR"] / file
  createDir(path.parentDir)
  writeFile(path, content)

proc visualRecording*(s: StageState) =
  ## The visual fixture's `gl_scene` recording (made by ct-mcr, committed in
  ## the `examples/recordings` submodule), copied into the run and opened with
  ## the real `ct_gfx_player`; a missing recording or player is a failed
  ## stage, named. The copy is the run's: opening a recording writes beside
  ## it, and the committed one is never changed.
  let skip = visualFixtureMissing()
  if skip.len > 0:
    raise newException(IOError, "visual-recording: " & skip)
  let dest = s.root / "visual-gl-scene"
  removeDir(dest)
  copyDir(visualFixtureSource(), dest)
  s.launch.recording = dest
  # Visual Replay is licensed. The run's state is its own, so it carries no
  # user's license: the user here holds the test entitlement the product's
  # license helper issues (`ct-native-replay license
  # generate-visual-replay-test-license`, as the desktop's suites do).
  var helper = getEnv("CODETRACER_CT_NATIVE_REPLAY_CMD")
  if helper.len == 0:
    let player = getEnv("CODETRACER_CT_GFX_PLAYER_CMD")
    if player.len > 0 and fileExists(player.parentDir / "ct-native-replay"):
      helper = player.parentDir / "ct-native-replay"
  if helper.len == 0: helper = findExe("ct-native-replay")
  if helper.len == 0:
    raise newException(IOError, "visual-recording: ct-native-replay (the license " &
      "helper) is not found: set CODETRACER_CT_NATIVE_REPLAY_CMD")
  let license = s.root / "visual-replay.license.dat"
  let envFile = s.root / "visual-replay.env"
  let (output, code) = execCmdEx(quoteShellCommand([helper, "license",
    "generate-visual-replay-test-license", "--license-file", license,
    "--env-file", envFile]))
  if code != 0:
    raise newException(IOError, "visual-recording: the test license: " & output)
  for line in readFile(envFile).splitLines:
    let l = line.strip
    if not l.startsWith("export "): continue
    let eq = l.find('=')
    if eq < 0: continue
    var v = l[eq + 1 .. ^1]
    if v.len >= 2 and v[0] == '\'' and v[^1] == '\'': v = v[1 .. ^2]
    s.launch.env[l[7 ..< eq]] = v

proc visualReplayCapable*(s: StageState) =
  ## The prepared recording, copied into the run and given the graphics
  ## stream a visual recording carries (`gfx_stream/gfx_commands.dat`), so
  ## CodeTracer opens it as a visual-replay-capable trace. The player that
  ## answers it is the one `CODETRACER_VISUAL_REPLAY_FAKE_PLAYER` selects
  ## (set with `front-end-options { env: … }`). The shared recording is never
  ## changed.
  if s.launch.recording.len == 0:
    raise newException(ValueError,
      "visual-replay-capable: no recording — call record-program first")
  let dest = s.root / "visual-recording"
  removeDir(dest)
  copyDir(s.launch.recording, dest)
  createDir(dest / "gfx_stream")
  writeFile(dest / "gfx_stream" / "gfx_commands.dat", "")
  s.launch.recording = dest

proc nativeRecordingStage*(s: StageState) =
  ## The native fixture (codetracer-native-test-programs' C sudoku solver)
  ## recorded with rr, as the native suites record it; a missing recorder,
  ## program or replay engine is a failed stage, named.
  let rec = nativeRecording()
  if not rec.ok:
    raise newException(IOError, "native-recording: " & missingNativePrereq(rec))
  s.launch.recording = rec.tracePath

proc frontEndOptions*(s: StageState; options: JsonNode; term: string;
                      env: JsonNode = nil) =
  ## Command-line options the front-end starts with (`name: value` becomes
  ## `--name=value`, an empty value `--name`), the terminal type the
  ## terminal flavour announces (`TERM`), and environment variables (a
  ## `$project` in a value is the stage's project folder) — the options,
  ## terminals and environment a user starts the product with.
  if options != nil and options.kind == JObject:
    for k, v in options:
      let val = (if v.kind == JString: v.getStr else: $v)
      s.launch.flags.add(if val.len == 0: "--" & k else: "--" & k & "=" & val)
  if term.len > 0: s.launch.env["TERM"] = term
  if env != nil and env.kind == JObject:
    for k, v in env:
      s.launch.env[k] = v.getStr.replace("$project", s.launch.project)

proc delayStopDrawing*(s: StageState; ms: int) =
  ## THE ONE STAND-IN in the pack's stages: the front-end holds each move's
  ## answer `ms` milliseconds before it draws the stop
  ## (`CODETRACER_TEST_DELAY_STOP_MS`, honoured only with
  ## `CODETRACER_IN_UI_TEST` set — the terminal's `tui_session.applyOutcome`,
  ## the desktop's `middleware` on `ct/complete-move`). It changes nothing a
  ## sync condition is allowed to rely on — the window still shows the move
  ## in flight until it draws the stop — and widens the gap between the two
  ## from one frame to one a scenario can observe, so a `replay-idle` that
  ## fires before the stop is shown fails its scenario instead of passing by
  ## luck of scheduling.
  if ms <= 0:
    raise newException(ValueError, "delay-stop-drawing: ms must be positive")
  s.launch.env["CODETRACER_IN_UI_TEST"] = "1"
  s.launch.env["CODETRACER_TEST_DELAY_STOP_MS"] = $ms

proc dropRecordedFile*(s: StageState; name: string) =
  ## The prepared recording, copied into this run's root without the
  ## recorded source file `name`: a recording that lacks one of its files.
  if s.launch.recording.len == 0:
    raise newException(ValueError, "drop-recorded-file: no recording prepared")
  let copy = s.root / "recording-copy"
  removeDir(copy)
  copyDir(s.launch.recording, copy)
  var removed = 0
  for f in walkDirRec(copy / "files"):
    if f.extractFilename == name:
      removeFile(f)
      inc removed
  if removed != 1:
    raise newException(IOError, "drop-recorded-file: " & $removed &
                       " recorded files are named " & name)
  s.launch.recording = copy


# --- pw1: agents, reviews and build projects ----------------------------------

proc writeExecutable(path, content: string) =
  writeFile(path, content)
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec,
                            fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})

proc stubAgent*(s: StageState; agent: string) =
  ## The Agent Activity pane's agent, replaced: the pane starts `codex-acp`
  ## from `PATH` (`index/ipc_subsystems/acp_ipc.nim`), so a `codex-acp`
  ## wrapper around a stdio ACP agent written for the tests goes first on the
  ## front-end's `PATH`. The real agent needs a paid account and the network,
  ## and cannot be made to refuse a turn or hold one on demand; everything on
  ## CodeTracer's side of the ACP boundary stays real. The agents' own headers
  ## give the protocol they implement.
  let script =
    case agent
    of "refusing": repo() / "src/tests/gui/tests/agent-activity/fixtures/acp-refusing-agent.js"
    of "replay", "live": repo() / "src/tests/gui/tests/agent-activity-deepreview/fixtures/acp-replay-agent.js"
    else: raise newException(ValueError, "stub-agent: unknown agent '" & agent & "'")
  let node = findExe("node")
  if node.len == 0:
    raise newException(IOError, "stub-agent: prerequisite missing: `node` is not on PATH")
  let dir = s.root / "stub-agent"
  createDir(dir)
  writeExecutable(dir / "codex-acp",
    "#!/bin/sh\nexec " & quoteShell(node) & " " & quoteShell(script) & " \"$@\"\n")
  s.launch.env["PATH"] = dir & ":" & getEnv("PATH")
  s.launch.env["CT_FAKE_ACP_LOG"] = dir / "methods.log"
  if agent == "live":
    # The native front-ends speak ACP themselves and start the agent the
    # environment names: the replay agent's live session, which answers a
    # prompt with the review-evidence turn, streamed.
    createDir(dir / "evidence")
    s.launch.env["CODETRACER_AGENT_ACP_COMMAND"] = node
    s.launch.env["CODETRACER_AGENT_ACP_ARGS"] = script & " --evidence --evidence-dir=" &
      (dir / "evidence") & " --live-delay-ms=50 --prompt-log=" & (dir / "prompts.jsonl")

proc reviewSession*(s: StageState; run: string; live: bool) =
  ## A review's agent session, resolved the way `ct review` resolves one
  ## (`ct/review_session.resolveReviewSession`, over the replay agent through
  ## nim-agents), handed to the front-end with `--review-session`, beside the
  ## recording it opens. `run`: `evidence` (two collections of review
  ## evidence, each with its dataset) or `test-run` (a `ct test` run whose
  ## test is the recording). `live`: the Agent Activity pane's own agent is
  ## the replay agent too, so a prompt typed there is answered over ACP.
  ## The replay agent is the suites' documented stand-in (its header says
  ## why): a production agent cannot hold a known session on demand.
  let replayAgent = repo() / "src/tests/gui/tests/agent-activity-deepreview/fixtures/acp-replay-agent.js"
  let sample = repo() / "src/tests/gui/tests/deepreview/fixtures/sample-review.json"
  let node = findExe("node")
  if node.len == 0:
    raise newException(IOError, "review-session: prerequisite missing: `node` is not on PATH")
  let dir = s.root / "review-session"
  let evidence = dir / "evidence"
  createDir(evidence)
  proc dataset(target, title: string; first, last: int) =
    var d = parseJson(readFile(sample))
    d["sessionTitle"] = %title
    var files = newJArray()
    for i in first ..< last: files.add d["files"][i]
    d["files"] = files
    writeFile(target, $d)
  dataset(evidence / "iteration-1.json", "Iteration one", 0, 2)
  dataset(evidence / "iteration-2.json", "Iteration two", 2, 3)
  let args =
    case run
    of "evidence": @[replayAgent, "--evidence", "--evidence-dir=" & evidence]
    of "test-run":
      if s.launch.recording.len == 0:
        raise newException(ValueError, "review-session: test-run needs a recording first (record-program)")
      @[replayAgent, "--test-run", "--trace-dir=" & s.launch.recording]
    else: raise newException(ValueError, "review-session: unknown run '" & run & "'")
  let spec = ReviewSessionRefSpec(sessionId: "session-fixture", backend: "acp",
                                  workspacePath: dir, agentCommand: node, agentArgs: args)
  let file = writeResolvedReviewSession(resolveReviewSession(spec), dir)
  if file.len == 0:
    raise newException(IOError, "review-session: the session was not written")
  s.launch.flags.add "--review-session=" & file
  # the front-end runs outside any repository: the VCS pane then shows the
  # review a card opens, not the working tree it was started in
  s.launch.workDir = dir
  if live:
    s.launch.env["CODETRACER_AGENT_ACP_COMMAND"] = node
    s.launch.env["CODETRACER_AGENT_ACP_ARGS"] = replayAgent & " --evidence --evidence-dir=" &
      evidence & " --live-delay-ms=100"

proc reviewDataset*(s: StageState; variant: string) =
  ## A review dataset (`deepreview/fixtures/sample-review.json`), written into
  ## the run's root as the variant asks, and the review the next
  ## `open-review` opens. A session reference names the replay agent
  ## (`agent-activity-deepreview/fixtures/acp-replay-agent.js`), which the
  ## review resolves the way `ct review collect` stamps it: by reference.
  let sample = repo() / "src/tests/gui/tests/deepreview/fixtures/sample-review.json"
  let dir = s.root / "review"
  createDir(dir)
  let replayAgent = repo() / "src/tests/gui/tests/agent-activity-deepreview/fixtures/acp-replay-agent.js"
  proc withSession(id: string; args: seq[string]): JsonNode =
    result = parseJson(readFile(sample))
    result["session"] = %*{"sessionId": id, "backend": "acp", "workspacePath": dir,
                           "taskId": "", "agentCommand": replayAgent, "agentArgs": args,
                           "endpoint": ""}
  var dataset: JsonNode
  case variant
  of "plain":
    dataset = parseJson(readFile(sample))
  of "session":
    dataset = withSession("session-fixture", @[])
  of "session-pruned":
    dataset = withSession("session-pruned", @[])
  of "test-run":
    createDir(dir / "review-trace")
    dataset = withSession("session-fixture", @["--test-run", "--trace-dir=" & dir / "review-trace"])
  of "test-run-partial":
    dataset = withSession("session-fixture", @["--test-run-partial"])
  of "evidence":
    # The datasets the replayed session's evidence calls name: two that
    # exist, one cleaned up (`gone.json`, never written).
    let evidence = dir / "evidence"
    createDir(evidence)
    for (name, title, a, b) in [("iteration-1.json", "DeepReview: iteration one", 0, 2),
                                ("iteration-2.json", "DeepReview: iteration two", 2, 3)]:
      var d = parseJson(readFile(sample))
      d["sessionTitle"] = %title
      var files = newJArray()
      for i in a ..< b: files.add d["files"][i]
      d["files"] = files
      writeFile(evidence / name, $d)
    dataset = withSession("session-fixture", @["--evidence", "--evidence-dir=" & evidence])
  else:
    raise newException(ValueError, "review-dataset: unknown variant '" & variant & "'")
  let path = dir / (variant & ".json")
  writeFile(path, pretty(dataset))
  s.launch.review = path

const
  CompilerNargoOutput = "\e[1m\e[38;5;9merror\e[0m: Expected type bool, found type Field\n" &
    "  \e[1m\e[38;5;12m-->\e[0m src/main.nr:3:19\n   |\n 3 |     let b: bool = a;\n" &
    "   |                   ^ Expected type bool, found type Field\n\n" &
    "\e[1m\e[38;5;9merror\e[0m: Aborting due to 1 previous error\n"
  CompilerTscOutput = "src/index.ts(4,7): error TS2322: Type 'string' is not assignable to type 'number'.\n" &
    "src/index.ts(7,7): error TS2322: Type 'number' is not assignable to type 'string'.\n" &
    "src/index.ts(11,17): error TS2339: Property 'nonExistent' does not exist on type '{}'.\n" &
    "\nFound 3 errors.\n"
  CompilerGccOutput = "main.c:10:5: \e[1;31merror:\e[0m expected ';' before '}' token\n" &
    "   10 |     printf(\"hello\")\n      |     ^~~~~~\n" &
    "main.c:15:12: \e[1;35mwarning:\e[0m unused variable 'x' [-Wunused-variable]\n"

proc projectFixture*(s: StageState; name: string) =
  ## A named project, written into the run's root, and the folder the next
  ## `open-project` (`folder: $project`) opens. Its `.codetracer/build.yaml`
  ## declares the tasks the desktop's main process runs for real.
  let root = s.root / ("project-" & name)
  removeDir(root)
  createDir(root)
  proc tasks(lines: varargs[string]) =
    createDir(root / ".codetracer")
    writeFile(root / ".codetracer" / "build.yaml", "tasks:\n" & lines.join("\n") & "\n")
  case name
  of "c-build-tasks":
    # The PLAT-56 project: the real gcc fails on main.c with two errors and
    # a warning, and builds ok.c.
    createDir(root / "src")
    writeFile(root / "src" / "main.c", Plat56MainC)
    writeFile(root / "src" / "ok.c", Plat56OkC)
    tasks("  fail:", "    command: \"" & Plat56FailCommand & "\"", "    default: true",
          "  pass:", "    command: \"" & Plat56PassCommand & "\"",
          "  slow:", "    command: \"sleep 30\"",
          "  clean:", "    command: \"gcc -fdiagnostics-color=always -c src/ok.c -o /dev/null\"")
  of "noir-build":
    createDir(root / "src")
    writeFile(root / "Nargo.toml", Plat55NargoToml)
    writeFile(root / "src" / "main.nr", Plat55MainNr)
    writeFile(root / "src" / "util.nr", Plat55UtilNr)
  of "run-build-saves":
    # The build prints the file it read, so what it saw is on screen.
    writeFile(root / "note.c", "int on_disk = 1;\n")
    tasks("  show:", "    command: \"cat note.c\"", "    default: true")
  of "lone-file":
    writeFile(root / "lone.c", "int lone_marker = 1;\n")
  of "lone-file-task":
    writeFile(root / "lone.c", "int lone_marker = 1;\n")
    tasks("  check:", "    command: \"grep -c lone_marker lone.c\"")
  of "build-streams":
    # Plain progress on stdout and on stderr: no location, no severity word.
    writeFile(root / "README", "build-streams\n")
    tasks("  streams:",
          "    command: \"printf 'Compiling main\\\\nLinking main\\\\n'; printf 'progress: 2 of 2 units done\\\\n' >&2\"",
          "    default: true")
  of "compiler-output":
    # Each compiler's diagnostics as it prints them, printed by a task.
    writeFile(root / "nargo.txt", CompilerNargoOutput)
    writeFile(root / "tsc.txt", CompilerTscOutput)
    writeFile(root / "gcc.txt", CompilerGccOutput)
    tasks("  nargo:", "    command: \"cat nargo.txt >&2; exit 1\"", "    default: true",
          "  tsc:", "    command: \"cat tsc.txt; exit 2\"",
          "  gcc:", "    command: \"cat gcc.txt >&2; exit 1\"")
  of "vcs-two-hunks":
    # A git repository whose newest commit rewrites two regions of src/main.nim
    # twenty lines apart: its diff has added, removed and context lines in
    # TWO hunks.
    proc mainNim(first, last: string): string =
      result = "proc main() =\n  echo \"" & first & "\"\n"
      for i in 0 ..< 20: result.add "  echo \"filler " & $i & "\"\n"
      result.add "  echo \"" & last & "\"\n  echo \"unchanged\"\n"
    proc git(args: varargs[string]) =
      let (output, code) = execCmdEx("git " & @args.quoteShellCommand, workingDir = root)
      if code != 0:
        raise newException(IOError, "project-fixture " & name & ": git " & @args.join(" ") & ": " & output)
    createDir(root / "src")
    writeFile(root / "README.md", "# VCS diff fixture\n")
    writeFile(root / "src" / "main.nim", mainNim("first", "tail"))
    git("init", ".")
    for (k, v) in [("user.email", "tests@codetracer.invalid"), ("user.name", "CodeTracer Tests"),
                   ("commit.gpgsign", "false")]:
      git("config", k, v)
    git("add", ".")
    git("commit", "-m", "initial")
    writeFile(root / "src" / "main.nim", mainNim("second", "TAIL"))
    git("add", ".")
    git("commit", "-m", "change the greeting")
  of "vcs-history", "vcs-document":
    # `vcs-history`: src/app.nim's history — a baseline, a commit that edits
    # line 20 of 41, then one that rewrites the file; `vcs-document`: one
    # commit touching both src/main.nim and lib/helper.py, 120 lines each.
    proc git(args: varargs[string]) =
      let (output, code) = execCmdEx("git " & @args.quoteShellCommand, workingDir = root)
      if code != 0:
        raise newException(IOError, "project-fixture " & name & ": git " & @args.join(" ") & ": " & output)
    proc commitAll(message: string) =
      git("add", ".")
      git("commit", "-m", message)
    git("init", ".")
    for (k, v) in [("user.email", "tests@codetracer.invalid"), ("user.name", "CodeTracer Tests"),
                   ("commit.gpgsign", "false")]:
      git("config", k, v)
    if name == "vcs-history":
      proc appNim(tag: string): string =
        result = "proc main() =\n"
        for i in 1 .. 40:
          result.add(if i == 20: "  echo \"" & tag & " 20\"\n" else: "  echo \"alpha " & $i & "\"\n")
      createDir(root / "src")
      writeFile(root / "src" / "app.nim", appNim("alpha"))
      commitAll("baseline")
      writeFile(root / "src" / "app.nim", appNim("beta"))
      commitAll("edit the middle")
      writeFile(root / "src" / "app.nim", "proc main() =\n  echo \"the file was rewritten\"\n")
      commitAll("replace the file")
    else:
      proc numbered(prefix, word: string): string =
        for i in 0 ..< 120: result.add prefix & word & " " & $i & "\n"
      createDir(root / "src")
      createDir(root / "lib")
      writeFile(root / "src" / "main.nim", numbered("echo \"", "before\""))
      writeFile(root / "lib" / "helper.py", numbered("print('", "before')"))
      commitAll("initial")
      writeFile(root / "src" / "main.nim", numbered("echo \"", "after\""))
      writeFile(root / "lib" / "helper.py", numbered("print('", "after')"))
      commitAll("touch both files")
  of "noir-suite":
    # A Noir crate with one passing and one failing test and the inputs its
    # program runs with (Prover.toml). A passing `ct test run` publishes a
    # certificate: both certificate stores are this run's own.
    createDir(root / "src")
    writeFile(root / "Nargo.toml", "[package]\nname = \"desktop_suite\"\ntype = \"bin\"\n" &
      "authors = [\"\"]\n\n[dependencies]\n")
    writeFile(root / "src" / "main.nr", "fn main(x: Field, y: pub Field) {\n    assert(x != y);\n}\n\n" &
      "#[test]\nfn test_passes() {\n    main(1, 2);\n}\n\n#[test]\nfn test_fails() {\n    main(1, 1);\n}\n")
    writeFile(root / "Prover.toml", "x = \"1\"\ny = \"2\"\n")
    for (k, d) in [("TEST_CERTIFICATES_DIR", "certificates-user"), ("TEST_CERTIFICATES_SYSTEM_DIR", "certificates-system")]:
      createDir(s.root / d)
      s.launch.env[k] = s.root / d
  of "git-lazy-tree":
    # A committed git repository whose folders the Files pane lists one level
    # per load: `src` and `src/db` each arrive as a "Loading..." stub that a
    # user's expand fills in (`index/files.FilesystemLoadDepth`).
    writeFile(root / "README.md", "# Edit mode fixture\n")
    createDir(root / "src" / "db")
    writeFile(root / "src" / "main.nim", "proc main() =\n  echo \"edit mode\"\n")
    writeFile(root / "src" / "db" / "store.nim", "proc store() =\n  echo \"lazy child\"\n")
    for args in [@["init", "."], @["config", "user.email", "tests@codetracer.invalid"],
                 @["config", "user.name", "CodeTracer Tests"], @["config", "commit.gpgsign", "false"],
                 @["add", "."], @["commit", "-m", "initial"]]:
      let (output, code) = execCmdEx("git " & args.quoteShellCommand, workingDir = root)
      if code != 0:
        raise newException(IOError, "project-fixture git-lazy-tree: git " & args.join(" ") & ": " & output)
  else:
    raise newException(ValueError, "project-fixture: unknown project '" & name & "'")
  s.launch.project = root
  s.launch.workDir = root

proc gitWorkspace*(s: StageState) =
  ## A committed git repository the agent works on in its own worktree.
  let root = s.root / "git-workspace"
  removeDir(root)
  createDir(root / "src")
  writeFile(root / "src" / "feature.nim", "proc featureValue*(): int =\n  1\n")
  writeFile(root / "feature_test.nim", "import src/feature\n\ndoAssert featureValue() == 1\n")
  for args in [@["init", "."], @["config", "user.email", "codetracer-gui@example.invalid"],
               @["config", "user.name", "CodeTracer GUI E2E"], @["config", "commit.gpgsign", "false"],
               @["add", "."], @["commit", "-m", "Initial fixture"]]:
    let (output, code) = execCmdEx("git " & args.quoteShellCommand, workingDir = root)
    if code != 0:
      raise newException(IOError, "git-workspace: git " & args.join(" ") & ": " & output)
  s.launch.project = root
  s.launch.workDir = root

proc agentHarbor*(s: StageState; scenario = "worktree-feature-evidence") =
  ## The real Agent Harbor the worktree session runs on. There is no
  ## stand-in: the session's whole point is Harbor's worktree and its task
  ## history, so without a server this is a missing prerequisite, named.
  ## `scenario` names the mock agent's script under
  ## `fixtures/agent-harbor/`.
  let url = getEnv("AGENT_HARBOR_M7_BASE_URL")
  if url.len == 0:
    raise newException(IOError, "agent-harbor: prerequisite missing: AGENT_HARBOR_M7_BASE_URL " &
      "(a real Agent Harbor REST server prepared with the CodeTracer worktree scenario)")
  # The server runs each session through `ah` (`branch create`, then `agent
  # record`, the ACP client serving the mock agent's terminal requests); an
  # `ah` older than the server leaves every command the agent runs at exit -1
  # with nothing executed. Whoever started the server names the matching
  # build here, as they put it first on the server's PATH.
  let ahBin = getEnv("AH_BIN")
  if ahBin.len == 0 or not fileExists(ahBin):
    raise newException(IOError, "agent-harbor: prerequisite missing: AH_BIN " &
      "(the ah CLI built at the same agent-harbor revision as the M7 server, first on " &
      "its PATH)" & (if ahBin.len > 0: "; no file at " & ahBin else: ""))
  # …with its own state: a newer `ah` on the machine migrates the user's
  # Agent Harbor database past what the pinned one reads, and `ah branch
  # create` then refuses to run ("migration … was previously applied but is
  # missing"), so no session gets a worktree.
  if getEnv("AH_HOME").len == 0:
    raise newException(IOError, "agent-harbor: prerequisite missing: AH_HOME " &
      "(a state directory of the M7 server's own, not the user's Agent Harbor home)")
  for k in ["AGENT_HARBOR_M7_BASE_URL", "AGENT_HARBOR_M7_API_KEY", "AGENT_HARBOR_M7_SCENARIO",
            "AGENT_HARBOR_M7_MOCK_AGENT_BINARY", "AH_BIN", "AH_HOME"]:
    if existsEnv(k): s.launch.env[k] = getEnv(k)
  # The front-end's own configuration of that server (codetracer-pm
  # Agentic-Coding-Integration.md §6.8): its URL and key, and the agent it
  # runs — Harbor's mock agent, which mocks only the LLM, on the
  # codetracer-owned scenario whose evidence step runs the real
  # `ct agent evidence` (fixtures/agent-harbor/worktree-feature-evidence.yaml).
  s.launch.env["CODETRACER_AGENT_HARBOR_URL"] = url
  if existsEnv("AGENT_HARBOR_M7_API_KEY"):
    s.launch.env["CODETRACER_AGENT_HARBOR_API_KEY"] = getEnv("AGENT_HARBOR_M7_API_KEY")
  let agent = getEnv("AGENT_HARBOR_M7_MOCK_AGENT_BINARY")
  if agent.len == 0:
    raise newException(IOError, "agent-harbor: prerequisite missing: " &
      "AGENT_HARBOR_M7_MOCK_AGENT_BINARY (Agent Harbor's mock agent)")
  s.launch.env["CODETRACER_AGENT_HARBOR_AGENT"] = agent
  # `--disable-follower`: the mock agent runs each command as itself. Without
  # it, it asks for `ah show-sandbox-execution "<cmd>"` instead, which shows a
  # sandboxed command's output to a terminal client and runs nothing on a
  # server: every command then ends at exit -1 with no output (Agent Harbor's
  # own REST harness passes it for the same reason, `rest_task_harness.rs`).
  let script = repo() / "src/tests/scenarios/fixtures/agent-harbor" / (scenario & ".yaml")
  if not fileExists(script):
    raise newException(IOError, "agent-harbor: no mock agent scenario " & script)
  s.launch.env["CODETRACER_AGENT_HARBOR_AGENT_ARGS"] = $(%*["--disable-follower", "--scenario",
    script])

proc plantEditLayout*(s: StageState; fixture: string) =
  ## A saved edit-mode layout a previous session left behind
  ## (`$CODETRACER_HOME/config/default_edit_layout.json`), from the review
  ## fixtures (`deepreview/fixtures/<fixture>.json`).
  let src = repo() / "src/tests/gui/tests/deepreview/fixtures" / (fixture & ".json")
  if not fileExists(src):
    raise newException(IOError, "plant-edit-layout: no layout fixture " & src)
  createDir(s.configDir)
  copyFile(src, s.configDir / "default_edit_layout.json")

# --- gpui -------------------------------------------------------------------

proc copyProject*(s: StageState; folder: string) =
  ## A copy of a project folder (a path under test-programs, or a single file
  ## there) in this run's project folder, so an Edit-mode scenario writes to
  ## its own files; `open-project` with `folder: $project` opens it.
  let rel = resolveProgram(folder)
  let src = if rel.isAbsolute: rel else: repo() / rel
  let dest = s.root / "project"
  removeDir(dest)
  if dirExists(src): copyDir(src, dest)
  elif fileExists(src):
    createDir(dest)
    copyFile(src, dest / src.extractFilename)
  else:
    raise newException(IOError, "copy-project: no folder or file " & src)
  s.launch.project = dest
  s.launch.workDir = dest

proc savedLayout*(s: StageState; file, ops: string) =
  ## The shared default with layout commands applied, saved as the
  ## front-end's own layout document — what a rearranged window leaves for
  ## its next start (the commands are `layout_model`'s, the product's own).
  if file.len == 0 or file.contains('/') or file.contains(".."):
    raise newException(ValueError, "saved-layout: '" & file & "' is not a file name")
  proc paneOf(n: string): PaneKind =
    for k in PaneKind:
      if $k == n: return k
    raise newException(ValueError, "saved-layout: no pane '" & n & "'")
  let shared = sharedDefaultLayout()
  var layout = initLayout(shared.tree, sharedDefaultDocked())
  for op in ops.split(','):
    let p = op.strip.split(':')
    if p.len == 0 or p[0].len == 0: continue
    let cmd =
      case p[0]
      of "dock":
        var edge = leBottom
        for e in LayoutEdge:
          if $e == p[2]: edge = e
        cmdDock(paneOf(p[1]), edge)
      of "activate": cmdActivateTab(paneOf(p[1]))
      of "merge": cmdMergeIntoStack(paneOf(p[1]), paneOf(p[2]))
      else: raise newException(ValueError, "saved-layout: unknown op '" & op & "'")
    let r = apply(layout, cmd)
    if r.kind != loApplied:
      raise newException(ValueError, "saved-layout: '" & op & "' was refused")
    layout = r.layout
  let path = s.launch.env["CODETRACER_TUI_LAYOUT_DIR"] / file
  createDir(path.parentDir)
  writeFile(path, $saveLayout(layout))

const
  FlameScene = "res://scenes/hcr2_probe.tscn"
  FlamePatchAt = 120

proc hcrFlame*(s: StageState; platform, edit, arm: string) =
  ## The hot-code-reload flame demo, prepared for a window whose palette runs
  ## "Apply Edit & Hot-Reload" (`src/tests/gui/tests/hcr-apply-edit/
  ## flame-hcr-driver.ts` resolves the same paths). The window gets the
  ## CODETRACER_HCR_* settings; a watcher started here runs the patched flame
  ## against the coordinator socket once the command opens it, which is what
  ## the demo's own harness did beside the test. A missing piece fails the
  ## stage, named.
  let want = if platform.len > 0: platform.toLowerAscii else: "linux"
  when not defined(windows):
    if want == "windows":
      raise newException(IOError, "hcr-flame: the Windows arm (the Windows " &
        "HCR driver, its .pdb and .dll) needs a Windows host; this is " & hostOS)
  if arm.len > 0 and arm notin ["green", "harness-launches", "live-edit"]:
    raise newException(ValueError, "hcr-flame: unknown arm '" & arm & "'")
  let workspace = repo().parentDir
  let flame = getEnv("CODETRACER_FLAME_DEMO_REPO", workspace / "codetracer-flame-demo")
  let engineRepo = workspace / "codetracer-engine-godot"
  var engine = ""
  for cand in [engineRepo / "bin" / "godot.linuxbsd.template_debug.x86_64.hcrq",
               engineRepo / "bin" / "godot.linuxbsd.template_debug.x86_64.hcrgpu"]:
    if fileExists(cand) and engine.len == 0: engine = cand
  if engine.len == 0:
    raise newException(IOError, "hcr-flame: prerequisite missing: no patchable Godot engine under " &
                       engineRepo / "bin" & " (codetracer-engine-godot, built with its HCR target)")
  let driver = getEnv("CODETRACER_HCR_DRIVER", flame / "artifacts" / "h3-driver" / "hcr_patch_driver")
  for (what, where) in [
      ("the flame demo checkout (codetracer-flame-demo)", flame),
      ("the imported Godot project (`just import` in the flame demo)", flame / ".godot"),
      ("the patchable FlameField GDExtension (`just gdext-hcr`)",
       flame / "bin" / "libflamefield.macos.template_debug.so"),
      ("the prebuilt HCR coordinator driver", driver),
      ("the apply-edit command", flame / "scripts" / "ct_hcr_apply_edit.py")]:
    if not (fileExists(where) or dirExists(where)):
      raise newException(IOError, "hcr-flame: prerequisite missing: " & what & ": " & where)
  let work = s.root / "hcr"
  createDir(work)
  let socket = "/tmp" / ("ct-hcr-" & $getCurrentProcessId() & ".sock")
  let ticks = work / "ticks-patched.log"
  writeFile(ticks, "")
  for (k, v) in [("CODETRACER_HCR_APPLY_EDIT_CMD", flame / "scripts" / "ct_hcr_apply_edit.py"),
                 ("CODETRACER_HCR_DRIVER", driver),
                 ("CODETRACER_HCR_EDIT", (if edit.len > 0: edit else: "rise_speed=5.4")),
                 ("CODETRACER_HCR_WAIT_FOR", ticks),
                 ("CODETRACER_HCR_MARKER", "CT_H2 frame=" & $FlamePatchAt & " "),
                 ("CODETRACER_HCR_MARKER_TIMEOUT_MS", "180000"),
                 ("CODETRACER_HCR_SOCKET", socket),
                 ("CODETRACER_HCR_REPORT", work / "apply-edit-report.json")]:
    s.launch.env[k] = v
  # The patched flame, started when the command the user runs opens the
  # coordinator's socket (and not before: the coordinator waits to read the
  # flame's own frame line before it publishes).
  let watcher = "for i in $(seq 1 1200); do [ -S " & quoteShell(socket) & " ] && break; sleep 0.1; done; " &
    "[ -S " & quoteShell(socket) & " ] || exit 0; " &
    "CT_H2_FRAMES=360 CT_H2_TICKFILE=" & quoteShell(ticks) & " REPRO_HCR_AGENT_SOCKET=" & quoteShell(socket) &
    " exec " & quoteShell(engine) & " --headless --path " & quoteShell(flame) & " --scene " & FlameScene &
    " > " & quoteShell(work / "patched.log") & " 2>&1"
  if arm in ["green", "harness-launches"]:
    # "Launch Under Live Edit (HCR)" runs the workspace's launch
    # configuration: a scratch workspace holding the flame project's launch
    # configuration, opened in Edit mode by `open-project $project`. It is
    # derived as the original test derived it (`flame_launch_under_hcr.spec.ts`):
    # `${workspaceFolder}` is the flame project, only this host's entry is
    # kept, and its session directory and output files are this run's. The
    # engine and the coordinator are the ones found above when the checked-in
    # names are not built here.
    let launchJson = flame / ".vscode" / "launch.json"
    if not fileExists(launchJson):
      raise newException(IOError, "hcr-flame: prerequisite missing: the flame project's " &
                         "launch configuration: " & launchJson)
    let parsed = parseJson(readFile(launchJson).replace("${workspaceFolder}", flame))
    var chosen: JsonNode = nil
    for c in parsed["configurations"]:
      if c.hasKey("hcr") and c["hcr"]{"platform"}.getStr == "linux": chosen = c
    if chosen.isNil:
      raise newException(IOError, "hcr-flame: the flame project's launch configuration has no linux HCR entry")
    if not fileExists(chosen["program"].getStr): chosen["program"] = %engine
    if not fileExists(chosen["hcr"]["coordinator"].getStr): chosen["hcr"]["coordinator"] = %driver
    chosen["hcr"]["sessionDir"] = %(work / "session")
    chosen["env"]["CT_H2_TICKFILE"] = %ticks
    chosen["env"]["CT_H2_OUT"] = %(work / "shots")
    var only = newJArray()
    only.add chosen
    parsed["configurations"] = only
    let ws = s.root / "hcr-workspace"
    createDir(ws / ".vscode")
    writeFile(ws / ".vscode" / "launch.json", pretty(parsed))
    s.launch.project = ws
    return
  if arm == "live-edit":
    # The Live Edit panel types into a running session: the session
    # coordinator listening, the patched flame dialled in, and the session's
    # `ready` file written after their handshake (`flame_live_edit_loop.spec.ts`
    # starts them in the same order beside the window).
    let session = work / "session"
    createDir(session)
    s.launch.env["CODETRACER_HCR_SESSION_DIR"] = session
    for k in ["CODETRACER_HCR_DRIVER", "CODETRACER_HCR_EDIT", "CODETRACER_HCR_WAIT_FOR",
              "CODETRACER_HCR_MARKER", "CODETRACER_HCR_MARKER_TIMEOUT_MS", "CODETRACER_HCR_SOCKET"]:
      s.launch.env.del(k)
    let loop = "rm -f " & quoteShell(socket) & "; " &
      quoteShell(driver) & " --socket " & quoteShell(socket) &
      " --target-symbol _ZN5flame8FlameSim15advanceExistingEv --session --session-dir " &
      quoteShell(session) & " --session-idle-timeout-ms 300000 > " &
      quoteShell(work / "driver.log") & " 2>&1 & " &
      "for i in $(seq 1 600); do [ -S " & quoteShell(socket) & " ] && break; sleep 0.1; done; " &
      "CT_H2_FRAMES=18000 CT_H2_MAX_FPS=60 CT_H2_TICKFILE=" & quoteShell(ticks) &
      " REPRO_HCR_AGENT_SOCKET=" & quoteShell(socket) &
      " exec " & quoteShell(engine) & " --headless --path " & quoteShell(flame) & " --scene " & FlameScene &
      " > " & quoteShell(work / "patched.log") & " 2>&1"
    discard startProcess("/bin/sh", args = ["-c", loop], options = {})
    let deadline = epochTime() + 100.0
    while not fileExists(session / "ready"):
      if epochTime() > deadline:
        raise newException(IOError, "hcr-flame: the live-edit session never became ready (" &
                           work / "driver.log" & ")")
      sleep(200)
    return
  discard startProcess("/bin/sh", args = ["-c", watcher], options = {})

# --- pw5 ----------------------------------------------------------------------

proc portableRecording*(s: StageState; platform: string) =
  ## A portable MCR recording made on another machine
  ## (`codetracer-example-recordings/mcr/<platform>/trace-portable.ct`, the
  ## sibling checkout), laid out as a recording folder the way it arrives on a
  ## user's machine: the container as `trace.ct`, the recorded program's source
  ## as `files/source.c`, and the binaries it bundles. It is the recording the
  ## next `open-recording` opens.
  if platform.len == 0 or platform.contains('/') or platform.contains(".."):
    raise newException(ValueError, "portable-recording: '" & platform & "' is not a platform name")
  let src = repo().parentDir / "codetracer-example-recordings" / "mcr" / platform
  let portable = src / "trace-portable.ct"
  if not fileExists(portable):
    raise newException(IOError, "portable-recording: prerequisite missing: " & portable &
      " (the codetracer-example-recordings sibling checkout, with its LFS files)")
  # A Windows recording carries Microsoft's system files by reference only
  # (they may not be published); its replay resolves them from the private
  # recordings' CAS remote (codetracer-pm MCR-Memory-Page-CAS.md §17.4). The
  # case fails, naming the variable, when that checkout is not named.
  if platform.startsWith("windows-"):
    let priv = getEnv("CODETRACER_PRIVATE_RECORDINGS")
    if priv.len == 0 or not dirExists(priv / "cas" / "files"):
      raise newException(IOError, "portable-recording: prerequisite missing: " &
        "CODETRACER_PRIVATE_RECORDINGS must name a codetracer-private-recordings " &
        "checkout holding cas/files/ (got '" & priv & "'): the Windows " &
        "recording's system files are resolved from it")
    let remotes = getEnv("CT_CAS_REMOTES")
    s.launch.env["CT_CAS_REMOTES"] =
      ("file://" & priv.absolutePath) & (if remotes.len > 0: " " & remotes else: "")
  let dest = s.root / ("portable-" & platform)
  removeDir(dest)
  createDir(dest / "files")
  copyFile(portable, dest / "trace.ct")
  let source = src / "source.c"
  if fileExists(source):
    let real = if symlinkExists(source): expandSymlink(source).absolutePath(src) else: source
    copyFile(real, dest / "files" / "source.c")
  if dirExists(src / "binaries"):
    copyDir(src / "binaries", dest / "binaries")
  s.launch.recording = dest

proc beamRecording*(s: StageState; language: string) =
  ## The BEAM recorder's canonical_flow fixture for `language` (elixir or
  ## erlang), recorded by the recorder's own fixture script
  ## (`codetracer-beam-recorder/scripts/prepare-beam-fixtures.sh`): an Erlang
  ## module is run as `erl -s canonical_flow main`, which `ct record` (it
  ## runs a `.erl` as an escript, through `main/1`) cannot do. It is the
  ## recording the next `open-recording` opens.
  if language notin ["elixir", "erlang"]:
    raise newException(ValueError, "beam-recording: unknown language '" & language & "'")
  let recorder = repo().parentDir / "codetracer-beam-recorder"
  let script = recorder / "scripts" / "prepare-beam-fixtures.sh"
  if not fileExists(script):
    raise newException(IOError, "beam-recording: prerequisite missing: " & script)
  let elixirOut = s.root / "beam" / "elixir-canonical-flow"
  let erlangOut = s.root / "beam" / "erlang-canonical-flow"
  createDir(s.root / "beam")
  let skip = if language == "erlang": "PREPARE_BEAM_FIXTURES_SKIP_ELIXIR=1 "
             else: "PREPARE_BEAM_FIXTURES_SKIP_ERLANG=1 "
  let (output, code) = execCmdEx(skip & "FORCE=1 bash " & quoteShell(script) & " " &
    quoteShell(elixirOut) & " " & quoteShell(erlangOut), workingDir = recorder)
  if code != 0:
    raise newException(IOError, "beam-recording " & language & ": the fixture script exited " &
      $code & "\n" & output)
  s.launch.recording = if language == "erlang": erlangOut else: elixirOut

# --- pw8: recordings a previous session left -------------------------------

proc knownRecording*(s: StageState) =
  ## The prepared recording, imported into this run's own list of recordings
  ## (`$CODETRACER_HOME`), as an earlier session leaves the recordings a user
  ## opened: the welcome screen lists it as a recent trace. The import is the
  ## one the desktop's binding makes before it opens a recording
  ## (`ct host --trace-path`, which imports and, with no client, exits).
  if s.launch.recording.len == 0:
    raise newException(ValueError, "known-recording: no recording prepared — call record-program first")
  let ct = findCtBinary()
  if ct.len == 0: raise newException(IOError, "known-recording: `ct` is not built")
  var env = newStringTable(modeCaseSensitive)
  for k, v in envPairs():
    if k notin ["CODETRACER_TRACE_ID", "CODETRACER_RECORDING_ID", "CODETRACER_CALLER_PID",
                "CODETRACER_PREFIX", "LD_PRELOAD"]:
      env[k] = v
  for k, v in s.launch.env: env[k] = v
  env["CODETRACER_IN_UI_TEST"] = "1"
  let p = startProcess(ct, workingDir = repo() / "src",
    args = ["host", "--trace-path", s.launch.recording, "0", "--port=0", "--idle-timeout=1ms",
            "--backend-socket-port=0", "--frontend-socket=0"],
    env = env, options = {poStdErrToStdOut})
  let output = p.outputStream.readAll()
  discard p.waitForExit(60_000)
  p.close()
  if "imported as trace id" notin output:
    raise newException(IOError, "known-recording: `ct host` did not import " &
                       s.launch.recording & ":\n" & output)

proc recordProjectFile*(s: StageState; rel, backend: string): string =
  ## A recording of a file in this run's own project folder (`$project/…`),
  ## made with `ct record` into the run's root and never cached: the
  ## scenario may edit and re-record that file.
  if s.launch.project.len == 0:
    raise newException(ValueError, "record-program: no project folder for $project/" & rel)
  if rel.contains("..") or rel.isAbsolute:
    raise newException(ValueError, "record-program: '" & rel & "' is not a path inside the project")
  let ct = findCtBinary()
  if ct.len == 0: raise newException(IOError, "record-program: `ct` is not built")
  let dest = s.root / "project-recording"
  removeDir(dest)
  createDir(dest.parentDir)
  let cmd = quoteShell(ct) & " record " &
            (if backend.len > 0: "--backend " & quoteShell(backend) & " " else: "") &
            "-o " & quoteShell(dest) & " " & quoteShell(s.launch.project / rel)
  let (output, code) = execCmdEx(cmd, workingDir = s.launch.project)
  if code != 0:
    raise newException(IOError, "record-program $project/" & rel & ": `ct record` exited " & $code & "\n" & output)
  if isUsableTraceDir(dest): return dest
  for kind, path in walkDir(dest):
    if kind == pcDir and isUsableTraceDir(path): return path
  raise newException(IOError, "record-program $project/" & rel & ": no recording in " & dest)

proc readOnlyFile*(s: StageState; rel: string) =
  ## A file of this run's project folder made read-only on disk (after it
  ## was recorded): a save to it fails, as it does on a file a user may not
  ## write.
  if rel.contains("..") or rel.isAbsolute or s.launch.project.len == 0:
    raise newException(ValueError, "read-only-file: '" & rel & "' is not a file of the project")
  setFilePermissions(s.launch.project / rel, {fpUserRead, fpGroupRead, fpOthersRead})

proc materializedRecording*(s: StageState; name: string) =
  ## A recording `scripts/materialize-recording.sh` produces from this tree
  ## (`cross-process-three-trace`: the account-balance demo's three
  ## recordings and their session), as the recording to open.
  if name.len == 0 or name.contains('/') or name.contains(".."):
    raise newException(ValueError, "materialized-recording: '" & name & "' is not a fixture id")
  let (output, code) = execCmdEx(quoteShell(repo() / "scripts" / "materialize-recording.sh") & " " &
                                 quoteShell(name), workingDir = repo())
  let lines = output.strip.splitLines
  let dir = if lines.len > 0: lines[^1].strip else: ""
  if code != 0 or dir.len == 0 or not dirExists(dir):
    raise newException(IOError, "materialized-recording " & name & ": exited " & $code & "\n" & output)
  s.launch.recording = dir

proc runStage*(s: StageState; use: string; args: JsonNode) =
  ## One stage call. `open-recording` / `open-project` only DECIDE the launch;
  ## the binding starts its own front-end from `s.launch` afterwards.
  s.stagesRun.add use
  case use
  of "record-program":
    let program = argStr(args, "program")
    if program.startsWith("$project/"):
      s.launch.recording = s.recordProjectFile(program["$project/".len .. ^1], argStr(args, "backend"))
    else:
      s.launch.recording = s.recordProgram(program, argStr(args, "backend"), argStr(args, "lang"),
                                           argStr(args, "stylus-trace"), argStr(args, "nim"))
  of "nim-project":
    s.nimProject(argStr(args, "program"), argInt(args, "static-line", 0),
                 argStr(args, "folder"), argStr(args, "file"))
  of "open-recording":
    let rec = argStr(args, "recording")
    if rec.len > 0:
      s.launch.recording = if rec.isAbsolute: rec else: repo() / rec
    if s.launch.recording.len == 0:
      raise newException(ValueError,
        "open-recording: no recording — call record-program or nim-project first, or pass `recording`")
    s.launch.width = argInt(args, "width", s.launch.width)
    s.launch.height = argInt(args, "height", s.launch.height)
    s.launch.tick = argInt(args, "tick", -1)
  of "open-project":
    var folder = argStr(args, "folder")
    if folder == "$project": folder = s.launch.project
    elif folder.len > 0 and not folder.isAbsolute:
      folder = repo() / resolveProgram(folder)
    if folder.len == 0:
      raise newException(ValueError, "open-project: no folder")
    s.launch.project = folder
    s.launch.recording = ""
    s.launch.file = argStr(args, "file")
    s.launch.workDir = folder
    # pw8: `from-inside: true` starts `ct edit .` with the folder as the
    # working directory, as a user does from a shell in it.
    s.launch.fromInside = not args.isNil and args{"from-inside"}.getBool(false)
    s.launch.width = argInt(args, "width", s.launch.width)
    s.launch.height = argInt(args, "height", s.launch.height)
  of "open-review":
    # `ct review <dataset>`: a DeepReview dataset (a path relative to the
    # repository, or absolute), opened in the review layout.
    # Without `dataset`, the one `review-dataset` wrote.
    let dataset = argStr(args, "dataset")
    if dataset.len > 0:
      let path = if dataset.isAbsolute: dataset else: repo() / dataset
      if not fileExists(path):
        raise newException(IOError, "open-review: no dataset at " & path)
      s.launch.review = path
    elif s.launch.review.len == 0:
      raise newException(ValueError, "open-review: no dataset — name one, or call review-dataset first")
    s.launch.recording = ""
    s.launch.project = ""
    s.launch.width = argInt(args, "width", s.launch.width)
    s.launch.height = argInt(args, "height", s.launch.height)
  of "select-keymap":
    let preset = argStr(args, "preset")
    if preset notin ["cua", "emacs", "vim", "kakoune"]:
      raise newException(ValueError, "select-keymap: unknown preset '" & preset & "'")
    s.launch.keymap = preset
  of "plant-config":
    s.plantConfig(argStr(args, "file"), argStr(args, "content"))
  of "write-project":
    s.writeProject(if args.isNil: nil else: args{"files"})
  of "plugin-package":
    s.pluginPackage(argStr(args, "package"), argStr(args, "captures-window-input"),
                    if args.isNil: nil else: args{"settings"})
  of "plant-state":
    s.plantState(argStr(args, "file"), argStr(args, "content"))
  of "visual-recording":
    s.visualRecording()
  of "visual-replay-capable":
    s.visualReplayCapable()
  of "native-recording":
    s.nativeRecordingStage()
  of "request-session":
    s.requestSession()
  of "fixture-project":
    s.fixtureProject(argStr(args, "name"))
  of "drop-recorded-file":
    s.dropRecordedFile(argStr(args, "name"))
  of "delay-stop-drawing":
    s.delayStopDrawing(argInt(args, "ms", 0))
  of "front-end-options":
    s.frontEndOptions(if args.isNil: nil else: args{"options"}, argStr(args, "term"),
                      if args.isNil: nil else: args{"env"})
  # --- pw1 ---
  of "stub-agent":
    s.stubAgent(argStr(args, "agent"))
  of "review-dataset":
    s.reviewDataset(argStr(args, "variant", "plain"))
  of "review-session":
    s.reviewSession(argStr(args, "run", "evidence"),
                    not args.isNil and args{"live"}.getBool(false))
  of "plant-edit-layout":
    s.plantEditLayout(argStr(args, "fixture"))
  of "project-fixture":
    s.projectFixture(argStr(args, "name"))
  of "git-workspace":
    s.gitWorkspace()
  of "agent-harbor":
    s.agentHarbor(argStr(args, "scenario", "worktree-feature-evidence"))
  of "open-welcome":
    s.launch.recording = ""
    s.launch.project = ""
    s.launch.review = ""
    s.launch.welcome = true
    s.launch.width = argInt(args, "width", s.launch.width)
    s.launch.height = argInt(args, "height", s.launch.height)
  of "copy-project":
    s.copyProject(argStr(args, "folder"))
  of "saved-layout":
    s.savedLayout(argStr(args, "file"), argStr(args, "ops"))
  # --- pw8 ---
  of "known-recording":
    s.knownRecording()
  of "read-only-file":
    s.readOnlyFile(argStr(args, "file"))
  of "materialized-recording":
    s.materializedRecording(argStr(args, "name"))
  of "start-from-layout":
    let layout = argStr(args, "layout")
    let src = currentSourcePath().parentDir.parentDir / "fixtures" / "layouts" / layout
    if not fileExists(src):
      raise newException(IOError, "start-from-layout: no layout fixture " & src)
    copyFile(src, s.launch.env["CODETRACER_TUI_LAYOUT_DIR"] / layout.extractFilename)
  of "hcr-flame":
    s.hcrFlame(argStr(args, "platform"), argStr(args, "edit"), argStr(args, "arm"))
  # --- pw5 ---
  of "portable-recording":
    s.portableRecording(argStr(args, "platform"))
  of "beam-recording":
    s.beamRecording(argStr(args, "language"))
  # --- pw6 ---
  of "add-recording":
    # A further recording, made the way `record-program` makes one, that the
    # front-end lists among its recent traces (it is imported into this run's
    # trace store before the front-end starts) without opening it.
    let rec = argStr(args, "recording")
    if rec.len > 0:
      let path = if rec.isAbsolute: rec else: repo() / rec
      if not (dirExists(path) or fileExists(path)):
        raise newException(IOError, "add-recording: no recording at " & path)
      s.launch.extra.add path
    else:
      s.launch.extra.add s.recordProgram(argStr(args, "program"), argStr(args, "backend"))
  else:
    raise newException(KeyError, "the CodeTracer pack has no stage '" & use & "'")

proc toJson*(s: StageState): JsonNode =
  ## The prepared launch, as `ct-scenario-stage` prints it for the desktop's
  ## binding.
  var env = newJObject()
  for k, v in s.launch.env: env[k] = %v
  %*{"root": s.root, "recording": s.launch.recording, "project": s.launch.project,
     "file": s.launch.file, "workDir": s.launch.workDir, "width": s.launch.width,
     "height": s.launch.height, "tick": s.launch.tick, "keymap": s.launch.keymap,
     "review": s.launch.review, "flags": s.launch.flags, "welcome": s.launch.welcome,
     "fromInside": s.launch.fromInside,
     "extra": s.launch.extra, "env": env}

proc removeStage*(s: StageState) =
  ## The run's scratch root, removed when the run ends.
  if s.root.len > 0 and s.root.startsWith(getTempDir()):
    removeDir(s.root)

proc saveTo*(s: StageState; path: string) =
  ## The state between two `ct-scenario-stage` calls (one per stage call).
  var j = s.toJson()
  j["stagesRun"] = %s.stagesRun
  writeFile(path, $j)

proc loadFrom*(path: string): StageState =
  let j = parseJson(readFile(path))
  result = StageState(root: j["root"].getStr)
  result.launch.recording = j["recording"].getStr
  result.launch.project = j["project"].getStr
  result.launch.file = j["file"].getStr
  result.launch.workDir = j["workDir"].getStr
  result.launch.width = j["width"].getInt
  result.launch.height = j["height"].getInt
  result.launch.tick = j["tick"].getInt
  result.launch.keymap = j["keymap"].getStr
  result.launch.review = j{"review"}.getStr
  result.launch.welcome = j{"welcome"}.getBool
  result.launch.fromInside = j{"fromInside"}.getBool
  for k, v in j["env"]: result.launch.env[k] = v.getStr
  for f in j{"flags"}.getElems: result.launch.flags.add f.getStr
  for f in j{"extra"}.getElems: result.launch.extra.add f.getStr
  for u in j{"stagesRun"}.getElems: result.stagesRun.add u.getStr
