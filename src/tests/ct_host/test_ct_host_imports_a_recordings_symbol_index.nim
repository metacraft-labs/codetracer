## test_ct_host_imports_a_recordings_symbol_index.nim
##
## `ct host --trace-path <folder>` imports a recording WITH the symbol index
## `ct record` wrote beside it (`symbols.json`), so the command palette's
## `:sym` finds the recording's functions in the imported copy.
##
## ## Why the claim matters
##
## `ct record` writes `symbols.json` (ctags over the recorded sources,
## `db_backend_record.recordSymbols`) into the recording folder, and the
## desktop reads it from the folder of the recording it opens
## (`index/traces.loadSymbols`). The importer copied the container, `rr/`,
## `files/` and `paths.json` into the recording store and left the index
## behind, so `:sym main` answered "No matching result found." in every
## recording the desktop opened through `ct host --trace-path`.
##
## ## What runs
##
## The real `ct host` (default `src/build-debug-repro/bin/ct`, or `CODETRACER_CT_BIN`)
## with a scratch `CODETRACER_HOME` and `TMPDIR`, on a copy of the shared
## native fixture recording (`frontend/tui/tests/fixtures/native_recording`)
## carrying a symbol index in the shape `recordSymbols` writes. The suite
## reads what the import wrote into the recording store and stops `ct host`
## once it has.
##
## Without `ct-native-replay` or `rr` the case skips, printing
## `MISSING-PREREQ SKIP:` with what is missing.
##
## No mocks.
##
## Lane: `ct-host-admission`, the lane of the real `ct host` binary.

import std/[os, unittest]

import ../../frontend/tui/tests/fixtures/native_recording
import ./ct_host_trace_import

const
  Index = """[{"name":"main","path":"/src/main.c","line":3,"kind":"function"}]"""
    ## The index `ct record` writes beside the recording.
  # …and the Nim compiler's macro source map `db_backend_record` copies to the
  # recording's root, which the replay loads from the folder it is given:
  # without it Toggle Macro Expansion answers nothing (codetracer-pm issue
  # 2026-11-15 "The desktop's Toggle Macro Expansion draws nothing on an rr Nim
  # recording").
  MacroMap = """{"schema":2,"expansions":[],"expandedEntries":{}}"""

proc scratch(): string =
  getTempDir() / "ct-host-symbols-import-" & $getCurrentProcessId()

proc importCopy(rec: NativeRecording, named = ""): HostedImport =
  ## Import a copy of `rec` that carries both files, giving `ct host` the
  ## copy's folder, or the file `named` in it. The caller removes `scratch()`.
  removeDir(scratch())
  createDir(scratch())
  let source = scratch() / "recording"
  copyDir(rec.tracePath, source)
  writeFile(source / "symbols.json", Index)
  writeFile(source / "macro_sourcemap_main.json", MacroMap)
  hostImport(if named.len > 0: source / named else: source, scratch())

proc textOf(path: string): string =
  if fileExists(path): readFile(path) else: "no file " & path.extractFilename

suite "ct host imports a recording's symbol index and macro source maps":

  test "the recording store's copy holds symbols.json, byte for byte":
    let rec = nativeRecording()
    if not rec.ok:
      echo "  ", missingNativePrereq(rec)
      skip()
    else:
      check fileExists(ctBinary)
      defer: removeDir(scratch())
      let imported = importCopy(rec)
      checkpoint("ct host output:\n" & imported.output)
      check imported.id.len == 36
      check fileExists(imported.folder / "trace.ct")
      # THE CLAIM: the symbol index and the macro source map came with it.
      check textOf(imported.folder / "symbols.json") == Index
      check textOf(imported.folder / "macro_sourcemap_main.json") == MacroMap

  test "the container file named in the recording's folder brings them too":
    let rec = nativeRecording()
    if not rec.ok:
      echo "  ", missingNativePrereq(rec)
      skip()
    else:
      check fileExists(ctBinary)
      defer: removeDir(scratch())
      let imported = importCopy(rec, "trace.ct")
      checkpoint("ct host output:\n" & imported.output)
      check imported.id.len == 36
      check fileExists(imported.folder / "trace.ct")
      # THE CLAIM: the symbol index and the macro source map came with it.
      check textOf(imported.folder / "symbols.json") == Index
      check textOf(imported.folder / "macro_sourcemap_main.json") == MacroMap
