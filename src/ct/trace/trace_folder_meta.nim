## trace_folder_meta.nim — what a recording folder says about itself: its
## program, working directory, arguments and recorded source paths, read from
## whichever on-disk shape the folder holds (a CTFS container's `meta.dat` and
## path table, or a materialized recording's sidecars).
##
## Split out of `storage_and_import.nim` (which re-exports it) so that a reader
## that only needs these facts does not pull in the trace index, git and the
## importer: the native front-ends' file tree (`host/native_host
## .recordingFileTree`) reads a recording's source paths and working directory
## here to find its source folders on the disk when the recording carries no
## copy of them (GitHub #892).

import ../utilities/ct_output
import std/[json, os]

import ctfs_sources, trace_container

export CtfsMetaDat

proc readMaterializedTraceMeta*(folder: string): CtfsMetaDat =
  ## Read the metadata of a legacy *materialized* `runtime_tracing`
  ## recording (a ``trace.bin`` event stream and its sidecars) into the
  ## same [CtfsMetaDat] record the CTFS path produces, so `importTrace`
  ## has exactly one downstream code path.
  ##
  ## The sidecars are:
  ##
  ## * ``trace_metadata.json`` — ``{"program", "args", "workdir",
  ##   "recorder": {"name", "version"}}``.  This is *not* the retired
  ##   M-REC-1.5 ``trace_db_metadata.json`` (a serialized Nim ``Trace``);
  ##   it is the recorder-authored descriptor the Rust replay engine
  ##   reads today.
  ## * ``trace_paths.json`` — a flat JSON array of source paths.
  ##
  ## No ``recording_id`` is carried by this shape, so the field is left
  ## empty and `importTrace` mints a fresh UUIDv7 — the same behaviour a
  ## CTFS container with an absent id gets.
  ##
  ## Missing or malformed sidecars are tolerated field-by-field: a
  ## browser recording whose ``trace_paths.json`` failed to flush is
  ## still replayable (the event stream carries `Path` records), it just
  ## has no pre-extracted source list.  A malformed *metadata* file, by
  ## contrast, raises — silently importing a recording with an empty
  ## program name would produce an unopenable entry in the trace list.
  var program = ""
  var workdir = ""
  var args: seq[string] = @[]

  let metadataPath = folder / MATERIALIZED_TRACE_METADATA_FILE
  if fileExists(metadataPath):
    var metadata: JsonNode
    try:
      metadata = parseFile(metadataPath)
    except CatchableError as e:
      raise newException(IOError,
        "malformed " & MATERIALIZED_TRACE_METADATA_FILE & " in " & folder &
        ": " & e.msg)
    if metadata.kind != JObject:
      raise newException(IOError,
        "malformed " & MATERIALIZED_TRACE_METADATA_FILE & " in " & folder &
        ": expected a JSON object, got " & $metadata.kind)
    if metadata.hasKey("program") and metadata["program"].kind == JString:
      program = metadata["program"].getStr
    if metadata.hasKey("workdir") and metadata["workdir"].kind == JString:
      workdir = metadata["workdir"].getStr
    if metadata.hasKey("args") and metadata["args"].kind == JArray:
      for arg in metadata["args"]:
        if arg.kind == JString:
          args.add(arg.getStr)

  var paths: seq[string] = @[]
  let pathsPath = folder / MATERIALIZED_TRACE_PATHS_FILE
  if fileExists(pathsPath):
    try:
      let parsed = parseFile(pathsPath)
      if parsed.kind == JArray:
        for path in parsed:
          if path.kind == JString:
            paths.add(path.getStr)
    except CatchableError as e:
      outputLine "WARNING: ignoring malformed ", MATERIALIZED_TRACE_PATHS_FILE,
        " in ", folder, ": ", e.msg

  # ``program`` seeds language detection and is what the trace list
  # shows, so fall back to the folder name rather than leaving it blank.
  if program.len == 0:
    program = folder.lastPathPart

  CtfsMetaDat(
    recordingId: "",
    program: program,
    workdir: workdir,
    args: args,
    paths: paths)

proc readTraceFolderMeta*(folder: string): CtfsMetaDat =
  ## Read the metadata of the single recording stored in `folder`,
  ## whichever on-disk shape it uses.  Raises `IOError` with a
  ## folder-specific diagnostic when the folder holds no recording.
  ##
  ## Session manifests are not a single recording, so they are not
  ## considered here (`allowSession = false`).
  let shape = detectTraceFolderShape(folder, allowSession = false)
  case shape.kind
  of TraceShapeCtfs:
    readCtfsMetaDat(shape.path)
  of TraceShapeMaterialized:
    readMaterializedTraceMeta(folder)
  else:
    raise newException(IOError, describeMissingTraceContainer(folder))
