## Importing a container file (`*.ct`) named on its own: what is taken from
## the folder the file is in, and the import itself.
##
## The folder is the user's (a download folder, the home folder), not the
## recording's, unless it is that recording's own folder
## (`isRecordingFolderOf`) or a folder made for this one download. From any
## other folder only the container is taken, and the recording's path list
## names no file of that folder.

import std/[os, strutils]
import ../../common/[types, trace_index, lang, recording_names]
import storage_and_import, recording_paths, trace_container, ctfs_sources

const RecordingLists = ["paths.json", "trace_paths.json"]

proc containersIn(folder: string): seq[string] =
  ## The containers directly in `folder`: plain `*.ct` files with the CTFS
  ## magic (a folder named `*.ct` is not one).
  for kind, path in walkDir(folder):
    if kind == pcFile and path.endsWith(".ct") and isPlainFile(path) and
        hasCtfsMagic(path):
      result.add path

proc isRecordingFolderOf*(folder, ctFile: string): bool =
  ## Whether `folder` is the recording whose container is `ctFile` (absolute,
  ## links resolved): the folder holds that container and no other one, names
  ## no session (`session.toml`), and holds a path list (`paths.json` or
  ## `trace_paths.json`), a plain file. The list marks the layout; what it says
  ## is the container's to say, which writes its own when it carries one.
  if findSessionManifestInFolder(folder).len > 0 or
      containersIn(folder) != @[ctFile]:
    return false
  for name in RecordingLists:
    if isPlainFile(folder / name):
      return true
  false

proc stageContainerFile*(ctFile, stage: string;
                         folderIsRecording = false): string =
  ## Put in `stage` what an import of the container file `ctFile` (absolute,
  ## links resolved) takes from its folder, and return the folder its path
  ## list is resolved against (`normalizeRecordingPathList`'s
  ## `recordingRoot`). The container always goes in, as `trace.ct`. Then:
  ##
  ## * `folderIsRecording`: the folder was made for this one download and
  ##   holds only what its storage manifest names, so all of it goes in
  ##   (plain files and folders; links are left out); the folder is returned;
  ## * a recording's own folder (`isRecordingFolderOf`): the rest of the
  ##   recording, `files/`, `rr/`, its path lists, `symbols.json` and the Nim
  ##   macro source maps, plain files and folders only; the folder is
  ##   returned;
  ## * any other folder: nothing else, and "" is returned, so the path list
  ##   names no file of the folder the container was found in.
  ##
  ## Raises when `ctFile` is not a plain file.
  if not copyPlainFile(ctFile, stage / CANONICAL_CT_FILE):
    raise newException(IOError,
      "the recording's container is not a plain file: " & ctFile)
  let folder = ctFile.parentDir
  if folderIsRecording:
    # A file `stage` has already is kept, the container as `trace.ct` too;
    # the container's copy under its own name is not kept beside it.
    copyRecordingTree(folder, stage)
    let name = ctFile.extractFilename
    if name != CANONICAL_CT_FILE and isPlainFile(stage / name):
      removeFile(stage / name)
    return folder
  if not isRecordingFolderOf(folder, ctFile):
    return ""
  for name in [RecordingFilesFolder, "rr"]:
    if dirExists(folder / name) and not symlinkExists(folder / name):
      copyRecordingTree(folder / name, stage / name)
  for name in RecordingLists:
    discard copyPlainFile(folder / name, stage / name)
  discard copyPlainFile(folder / RECORDING_SYMBOLS_FILE,
                        stage / RECORDING_SYMBOLS_FILE)
  for kind, path in walkDir(folder):
    let name = path.extractFilename
    if kind == pcFile and name.startsWith("macro_sourcemap") and
        name.endsWith(".json"):
      discard copyPlainFile(path, stage / name)
  folder

proc importContainerFile*(ctFilePath, stage: string;
                          folderIsRecording = false;
                          report: proc(message: string) = nil): Trace =
  ## Import the container file at `ctFilePath`, a link resolved: its
  ## recording is put in `stage`, an empty private folder that the caller
  ## makes and removes (`stageContainerFile`); its sources are taken out of
  ## the container (`materializeCtfsSources`) and its path list is
  ## normalised; then `importTrace` registers it and copies what it keeps
  ## into the recording's own folder. A container that is refused raises
  ## with the reason.
  let ctFile =
    try: expandFilename(ctFilePath)
    except OSError: absolutePath(ctFilePath)
  let recordingRoot = stageContainerFile(ctFile, stage, folderIsRecording)
  if materializeCtfsSources(stage / CANONICAL_CT_FILE, stage) and
      not report.isNil:
    report("extracted CTFS source metadata")
  if not fileExists(stage / "paths.json"):
    writeFile(stage / "paths.json", "[]")
  normalizeRecordingPathList(stage, recordingRoot = recordingRoot)
  result = importTrace(stage, NO_RECORDING_ID, NO_PID, LangUnknown,
                       traceKind = "rr")
  if not result.isNil:
    let imported = $result.outputFolder / CANONICAL_CT_FILE
    if fileExists(stage / CANONICAL_CT_FILE) and not fileExists(imported):
      copyFile(stage / CANONICAL_CT_FILE, imported)
