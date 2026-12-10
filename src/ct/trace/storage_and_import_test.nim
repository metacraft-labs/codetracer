import
  std/[ os, strutils, unittest ],
  source_paths,
  storage_and_import,
  ../../common/[ lang, target_axes ]

proc repoRoot(): string =
  ## ``<repo>/src/ct/trace`` -> ``<repo>``
  currentSourcePath.parentDir.parentDir.parentDir.parentDir

suite "trace storage/import source path handling":
  test "relative trace paths resolve from recorded workdir":
    let workdir = getTempDir() / "ct-storage-workdir"
    check resolveTraceSourcePath("src/main.nr", workdir) ==
      workdir / "src/main.nr"
    check tracePayloadRelativePath("src/main.nr", workdir) == "src/main.nr"

  test "absolute trace paths preserve legacy payload layout":
    let absolute = "/tmp/project/src/main.nr"
    check resolveTraceSourcePath(absolute, "/tmp/project") == absolute
    check tracePayloadRelativePath(absolute, "/tmp/project") ==
      "tmp/project/src/main.nr"

suite "a capture folder names the native recorder that made it":
  # The import path registers a capture under the recorder that made it
  # (`nativeCaptureApproach`, `withCaptureApproach`), not under the
  # language's default approach.  The end-to-end form, through `ct import`,
  # is `src/tests/cli/record_registered_axes_test.nim`; this suite pins each
  # rule, including the ones no capture there reaches.

  let root = getTempDir() / ("ct-capture-recorder-" & $getCurrentProcessId())
  removeDir(root)
  createDir(root)

  test "rr's trace directory says rr, a TTD manifest says TTD, neither says nothing":
    createDir(root / "rr-capture" / RrCaptureDirName)
    writeFile(root / "rr-capture" / "trace.ct", "")
    check nativeCaptureApproach(root / "rr-capture") == raRr
    createDir(root / "ttd-capture")
    writeFile(root / "ttd-capture" / TtdCaptureManifestName, "{}\n")
    check nativeCaptureApproach(root / "ttd-capture") == raTtd
    # An MCR recording (or a materialized one) is a container alone.
    createDir(root / "container-only")
    writeFile(root / "container-only" / "trace.ct", "")
    check nativeCaptureApproach(root / "container-only") == raUnknown
    check nativeCaptureApproach(root / "no-such-folder") == raUnknown
    # A FILE named `rr` is not rr's trace directory.
    createDir(root / "rr-file")
    writeFile(root / "rr-file" / RrCaptureDirName, "")
    check nativeCaptureApproach(root / "rr-file") == raUnknown

  test "the evidence is the one the replay routes a folder on":
    # `is_replay_worker_bundle` in the backend-manager sends a folder to the
    # replay worker on the same two names.  A rename on one side only would
    # register one recorder and replay another, so both are pinned here.
    let dapInit = readFile(
      repoRoot() / "src" / "backend-manager" / "src" / "dap_init.rs")
    check ("join(\"" & RrCaptureDirName & "\").is_dir()") in dapInit
    check ("join(\"" & TtdCaptureManifestName & "\").is_file()") in dapInit

  test "rr or TTD evidence decides the ISA and the approach, and nothing else":
    let nim = storageAxesOfLang(LangNim)
    check encodeAxesToken(nim) == "nim-native-unknown-mcr"
    check encodeAxesToken(nim.withCaptureApproach(raRr)) ==
      "nim-native-unknown-rr"
    check encodeAxesToken(nim.withCaptureApproach(raTtd)) ==
      "nim-native-unknown-ttd"
    # "The folder does not say" changes nothing.
    check nim.withCaptureApproach(raUnknown) == nim
    # Only a native replay recorder is evidence of one: a materializing
    # approach passed in leaves the axes as they were.
    check nim.withCaptureApproach(raInstrumentedRuntime) == nim
    check nim.withCaptureApproach(raVmEmulation) == nim
    # The language and the toolchain are not the recorder's to change.
    check nim.withCaptureApproach(raRr).language == slNim
    check nim.withCaptureApproach(raRr).toolchain == nim.toolchain
    # rr and TTD record native code, so a wasm guess is replaced.
    let wasmGuess = TargetAxes(language: slC, targetIsa: tiWasm,
                               toolchain: tcUnknown, approach: raVmEmulation)
    check encodeAxesToken(wasmGuess.withCaptureApproach(raRr)) ==
      "c-native-unknown-rr"
    # A capture whose language nothing recognised keeps the bare `unknown`.
    let unknown = storageAxesOfLang(LangUnknown)
    check unknown.withCaptureApproach(raRr) == unknown
    check encodeAxesToken(unknown.withCaptureApproach(raRr)) == "unknown"

  test "detectTraceAxes applies the evidence last, and the trace kind is no evidence":
    # An rr capture of a Nim binary: the binary names no language, the
    # nimcache's generated C does.
    let nimPaths = @["nix/store/x-glibc-dev/include/alloca.h",
                     "nimcache/@mmain.nim.c"]
    check encodeAxesToken(detectTraceAxes("/tmp/rec/main", nimPaths, "db",
                                          raRr)) == "nim-native-unknown-rr"
    check encodeAxesToken(detectTraceAxes("/tmp/rec/main", nimPaths, "rr",
                                          raTtd)) == "nim-native-unknown-ttd"
    # `ct record` hands MCR recordings over as kind "rr" as well, so the kind
    # alone leaves the language's default approach.
    check encodeAxesToken(detectTraceAxes("/tmp/rec/main", nimPaths, "rr")) ==
      "nim-native-unknown-mcr"
    # The db-kind wasm rule is a guess, and the evidence outranks it.
    check encodeAxesToken(detectTraceAxes("main.c", @[], "db")) ==
      "c-wasm-unknown-vm"
    check encodeAxesToken(detectTraceAxes("main.c", @[], "db", raRr)) ==
      "c-native-unknown-rr"
    # Nothing recognisable stays `unknown`, with evidence or without.
    check encodeAxesToken(detectTraceAxes("a.out", @[], "db", raRr)) ==
      "unknown"

  removeDir(root)
