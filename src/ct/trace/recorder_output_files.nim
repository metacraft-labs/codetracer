## recorder_output_files — what a recorder run left on disk. Native only: it
## reads file times, which the JavaScript target has no way to do, so it is
## kept out of the pure `recorder_output` that the main process imports.
##
## `ct record -o` can name a folder that holds a recording already. A recorder
## writes its recording where it likes in that folder, or none at all, so what
## the folder held is noted before it runs (`recordingFilesIn`) and compared
## with what is there afterwards.

import std/[algorithm, os, sequtils, strutils, tables, times]
import trace_container

type RecordingFiles* = Table[string, string]
  ## The files of a folder that make a recording, each with what says it is
  ## still the same file: its device, file id, size and last write.

const
  MaterializedFiles = @MATERIALIZED_TRACE_EVENT_FILES &
    @[MATERIALIZED_TRACE_METADATA_FILE, MATERIALIZED_TRACE_PATHS_FILE]
  RrFolderFiles = ["version", "events", "latest-trace"]
    ## An rr trace in the folder itself: `version` and `events`, or
    ## `latest-trace`.

proc fullPath(path: string): string =
  ## One spelling for a path: `out`, `out/` and `./out` name the same folder.
  path.absolutePath.normalizedPath

proc fileState(path: string): string =
  ## `""` when nothing is there. A link is looked at itself, not its target.
  try:
    let info = getFileInfo(path, followSymlink = false)
    $info.id.device & ":" & $info.id.file & ":" & $info.size & ":" &
      $info.lastWriteTime.toUnix & "." & $info.lastWriteTime.nanosecond
  except OSError:
    ""

proc filesOf(folder: string): seq[string] =
  ## The files of `folder` itself that make a recording, and those of `rr/`.
  ## rr can link the recorded program's own files into its trace, as
  ## `mmap_hardlink_*`: those are not written by a run.
  for kind, path in walkDir(folder):
    let name = path.extractFilename
    if name == "rr" and kind == pcDir:
      for part in walkDirRec(path, {pcFile, pcLinkToFile, pcLinkToDir}):
        if not part.extractFilename.startsWith("mmap_hardlink_"):
          result.add part
    elif name == "rr" or kind != pcDir and (name.endsWith(".ct") or
        name == SESSION_MANIFEST_FILE or name in MaterializedFiles or
        name in RrFolderFiles):
      result.add path

proc recordingFilesIn*(folder: string): RecordingFiles =
  ## What `folder` and the folders directly in it hold of recordings.
  let folder = fullPath(folder)
  for path in filesOf(folder):
    result[path] = fileState(path)
  for kind, inner in walkDir(folder):
    if kind in {pcDir, pcLinkToDir} and inner.extractFilename != "rr":
      for path in filesOf(inner):
        result[path] = fileState(path)

proc writtenAfter*(before: RecordingFiles; path: string): bool =
  ## Whether the file at `path` is new, or not the one noted in `before`.
  fileExists(path) and before.getOrDefault(fullPath(path)) != fileState(path)

proc recordingAmong*(files: RecordingFiles): string =
  ## A file that says there is a recording: a container, a session manifest,
  ## an event file or an rr trace. `""` without one.
  for path in toSeq(files.keys).sorted:
    let name = path.extractFilename
    if name.endsWith(".ct") or name in [SESSION_MANIFEST_FILE, "latest-trace", "rr"] or
        name in MATERIALIZED_TRACE_EVENT_FILES or
        name == "events" and files.hasKey(path.parentDir / "version"):
      return path
  ""

proc fileFromBefore*(before: RecordingFiles; folder: string): string =
  ## A file of the recording in `folder` that was there, just as it is, when
  ## `before` was noted; `""` when all of it was written after that.
  ##
  ## Looked at are the folder and, for a recorder that makes a folder of its
  ## own there, that one (`detectTraceFolderShape`, which `importTrace` asks
  ## too). Not only the container that is imported counts: a replay opens
  ## `rr/`, a session manifest, an rr trace in the folder itself or another
  ## container before it or instead of it. Without a container in the folder
  ## itself, the container can be one of any folder in it.
  let folder = fullPath(folder)
  let shape = detectTraceFolderShape(folder, allowSession = false)
  if shape.kind == TraceShapeMissing:
    return ""
  var folders = @[folder]
  if shape.folder != folder:
    folders.add shape.folder
  for part in folders:
    let rrHere = fileExists(part / "version") and fileExists(part / "events")
    for path in filesOf(part).sorted:
      if before.getOrDefault(path) != fileState(path):
        continue
      let name = path.extractFilename
      if path.parentDir == part:
        if name in ["version", "events"] and not rrHere:
          continue
        # Read only for a recording without a container.
        if name in MaterializedFiles and shape.kind == TraceShapeCtfs:
          continue
      return path
  if not filesOf(folder).anyIt(it.endsWith(".ct") and it.parentDir == folder):
    for path in toSeq(before.keys).sorted:
      if path.endsWith(".ct") and path.parentDir.parentDir == folder and
          before[path] == fileState(path):
        return path
  ""
