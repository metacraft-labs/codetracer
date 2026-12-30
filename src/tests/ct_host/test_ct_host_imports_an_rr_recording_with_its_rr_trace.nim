## test_ct_host_imports_an_rr_recording_with_its_rr_trace.nim
##
## `ct host --trace-path <folder>` given an rr recording's folder — the folder
## `ct-native-replay record` writes: the rr trace in `rr/` beside a
## metadata-only `trace.ct` — imports the recording WITH its rr trace, so the
## replay of the imported copy is the rr one. So does `ct host --trace-path
## <folder>/trace.ct`, the recording's container file named in its own folder.
## From any other folder the container file is imported alone.
##
## ## Why the claim matters
##
## The importer copied only the CTFS container into the recording store
## (`storage_and_import.importTrace`, the CTFS shape). The copy then held a
## `trace.ct` and no `rr/`; the replay server, which prefers `rr/` when a
## folder has one (`dap_server.rs::resolve_replay_trace_path`), found none,
## handed the container to the worker, and the worker read it as an MCR
## recording and refused: "ct-mcr binary not found". So the desktop opened an
## imported rr recording as an empty session (codetracer-pm issue
## `2026-11-01-importing-an-rr-recording-folder-drops-its-rr-trace.md`).
##
## ## What runs
##
## The real `ct host` (default `src/build-debug-repro/bin/ct`, or `CODETRACER_CT_BIN`)
## with a scratch `CODETRACER_HOME` and `TMPDIR`, on a real rr recording of the
## shared native fixture `codetracer-native-test-programs/c/sudoku_solver`
## (`frontend/tui/tests/fixtures/native_recording`). The suite reads what the
## import wrote into the recording store and stops `ct host` once it has; it
## does not need the hosted session.
##
## Without `ct-native-replay` or `rr` the case skips, printing
## `MISSING-PREREQ SKIP:` with what is missing.
##
## No mocks.
##
## Lane: `ct-host-admission`, the lane of the real `ct host` binary.

import std/[algorithm, os, strutils, unittest]

import ../../frontend/tui/tests/fixtures/native_recording
import ./ct_host_trace_import

proc filesUnder(dir: string): seq[string] =
  for path in walkDirRec(dir, relative = true):
    result.add path
  result.sort()

suite "ct host imports an rr recording with its rr trace":

  test "the recording store's copy holds the rr trace":
    let rec = nativeRecording()
    if not rec.ok:
      echo "  ", missingNativePrereq(rec)
      skip()
    else:
      check fileExists(ctBinary)
      let source = rec.tracePath
      require dirExists(source / "rr")
      require fileExists(source / "trace.ct")
      let scratch = getTempDir() / "ct-host-rr-import-" & $getCurrentProcessId()
      removeDir(scratch)
      defer: removeDir(scratch)
      let imported = hostImport(source, scratch)
      checkpoint("ct host output:\n" & imported.output)
      check imported.id.len == 36
      check fileExists(imported.folder / "trace.ct")
      # THE CLAIM: the rr trace came with it, file for file.
      check dirExists(imported.folder / "rr")
      if dirExists(imported.folder / "rr"):
        check filesUnder(imported.folder / "rr") == filesUnder(source / "rr")

  test "the recording's container file, named in its folder, brings the rr trace":
    let rec = nativeRecording()
    if not rec.ok:
      echo "  ", missingNativePrereq(rec)
      skip()
    else:
      check fileExists(ctBinary)
      let source = rec.tracePath
      require dirExists(source / "rr")
      require filesUnder(source / "rr").len > 0
      let scratch = getTempDir() / "ct-host-rr-file-import-" & $getCurrentProcessId()
      removeDir(scratch)
      defer: removeDir(scratch)
      let imported = hostImport(source / "trace.ct", scratch)
      checkpoint("ct host output:\n" & imported.output)
      check imported.id.len == 36
      check fileExists(imported.folder / "trace.ct")
      check dirExists(imported.folder / "rr")
      if dirExists(imported.folder / "rr"):
        check filesUnder(imported.folder / "rr") == filesUnder(source / "rr")

  test "a container file among unrelated files brings none of them":
    let rec = nativeRecording()
    if not rec.ok:
      echo "  ", missingNativePrereq(rec)
      skip()
    else:
      check fileExists(ctBinary)
      let scratch = getTempDir() / "ct-host-lone-file-import-" & $getCurrentProcessId()
      removeDir(scratch)
      defer: removeDir(scratch)
      # A folder that is not the recording's: no path list, and files under
      # the names a recording's folder uses.
      const unrelated = "a file that is not the recording's\n"
      let folder = scratch / "downloads"
      createDir(folder / "files")
      createDir(folder / "rr")
      copyFile(rec.tracePath / "trace.ct", folder / "trace.ct")
      for name in ["notes.txt", "other.c", "symbols.json",
                   "macro_sourcemap_main.json", "files" / "x.c", "rr" / "data"]:
        writeFile(folder / name, unrelated)
      let imported = hostImport(folder / "trace.ct", scratch)
      checkpoint("ct host output:\n" & imported.output)
      check imported.id.len == 36
      require fileExists(imported.folder / "trace.ct")
      check readFile(imported.folder / "trace.ct") == readFile(folder / "trace.ct")
      var copied: seq[string]
      for name in filesUnder(imported.folder):
        if readFile(imported.folder / name) == unrelated:
          copied.add name
      check copied.join(" ") == ""
