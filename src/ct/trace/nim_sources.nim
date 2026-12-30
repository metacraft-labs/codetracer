## nim_sources.nim — the Nim sources a native recording of a Nim program
## carries.
##
## `ct record` compiles a `.nim` program with the generated C kept in
## `<trace>/nimcache` (`recorder_dispatch.nimNativeCompileArgs`), and the
## recorder (rr through `ct-native-replay`, or `ct-mcr`) copies the files the
## binary's DWARF names into `<trace>/files/`. The DWARF names the generated
## C only: the Nim lines the replay stops on are found through the
## `<generated>.c.map` source maps beside the C (`--sourcemap:on`), so the
## Nim files themselves were never copied. A front-end that reads a stop's
## source from the recording (the terminal, the GPUI and zgui windows) then
## answered "No source for …/main.nim in this recording" on the program's
## own code, while one that reads the file from disk showed it.
##
## `bundleNimSources` copies every file a source map names into the
## recording's `files/` payload, under its absolute path with the root
## stripped — the layout the recorders use and
## `viewmodel/sdk/source_provider.resolvePayload` reads — and returns the
## paths it copied, so the caller can list them with the recording's other
## sources.

import ../utilities/ct_output
import std/[algorithm, json, os, strutils]

import recording_paths

proc payloadPathOf*(traceFolder, sourcePath: string): string =
  ## Where `sourcePath`'s copy goes in `traceFolder`'s `files/` payload: at
  ## its `recordingPathName`, its root dropped; `""` when that refuses it.
  let name = recordingName(sourcePath, absoluteAsName = true,
                           resolveDotParts = true).name
  if name.len == 0: "" else: traceFolder / RecordingFilesFolder / name

proc nimSourceMapSources*(nimcacheDir: string): seq[string] =
  ## Every absolute source path the `.c.map` files in `nimcacheDir` name, in
  ## the maps' file-name order and then their `sources`, each once. The maps
  ## are sorted because `walkDir` lists a directory in whatever order the file
  ## system keeps it, and the order here is the order of `trace_paths.json`.
  if not dirExists(nimcacheDir):
    return
  var maps: seq[string]
  for kind, path in walkDir(nimcacheDir):
    if kind in {pcFile, pcLinkToFile} and path.endsWith(".c.map"):
      maps.add path
  maps.sort()
  for map in maps:
    let doc =
      try: parseJson(readFile(map))
      except CatchableError: continue
    if doc.kind != JObject or not doc.hasKey("sources") or
        doc["sources"].kind != JArray:
      continue
    let root = doc{"sourceRoot"}.getStr
    for s in doc["sources"]:
      if s.kind != JString: continue
      var p = s.getStr
      if p.len == 0: continue
      if not p.isAbsolute and root.len > 0: p = root / p
      if not p.isAbsolute: continue
      if p notin result: result.add p

proc bundleNimSources*(traceFolder: string): seq[string] =
  ## Copy the Nim sources `<traceFolder>/nimcache`'s source maps name into
  ## the recording's `files/` payload; the paths copied. A source that is not
  ## on this machine is skipped (the recording is complete without it, as it
  ## is without any other missing source), and one already in the payload is
  ## left as it is.
  for source in nimSourceMapSources(traceFolder / "nimcache"):
    if not fileExists(source):
      continue
    let name = recordingName(source, absoluteAsName = true,
                             resolveDotParts = true).name
    if name.len == 0:
      continue
    if recordingFileOf(traceFolder, name).len == 0:
      # A copy the payload has already is kept; nothing replaces a file or
      # writes through a link there.
      let target = newRecordingFile(traceFolder, name)
      if target.len == 0:
        continue
      try:
        copyFile(source, target)
      except CatchableError:
        outputLine "warning: could not copy " & source & " into the recording: " &
          getCurrentExceptionMsg()
        continue
    result.add source

proc mergePathsJsonFile(pathsFile: string; sources: seq[string];
                        createIfMissing: bool) =
  if sources.len == 0:
    return
  var doc: JsonNode
  if fileExists(pathsFile):
    try:
      doc = parseJson(readFile(pathsFile))
    except CatchableError:
      return
    if doc.kind != JArray:
      return
  elif createIfMissing:
    doc = newJArray()
  else:
    return
  var have: seq[string]
  for p in doc:
    if p.kind == JString: have.add p.getStr
  var changed = not fileExists(pathsFile)
  for s in sources:
    if s notin have:
      doc.add %s
      have.add s
      changed = true
  if changed:
    writeFile(pathsFile, doc.pretty)

proc addToTracePaths*(traceFolder: string; sources: seq[string]) =
  ## List `sources` in `<traceFolder>/paths.json` (the M-REC-1.5 sidecar read
  ## by the frontend and native hosts) and, when present, in the legacy
  ## `<traceFolder>/trace_paths.json` sidecar so local Nim MCR and rr
  ## recordings expose their real source files instead of falling back to a
  ## raw `files/` directory walk.
  mergePathsJsonFile(traceFolder / "paths.json", sources, createIfMissing = true)
  mergePathsJsonFile(traceFolder / "trace_paths.json", sources, createIfMissing = false)
