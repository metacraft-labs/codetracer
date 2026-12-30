## The paths a recording names, and the files below its `files/` folder.
##
## A recording's path list (`paths.json`, `trace_paths.json`, the paths in
## its container) comes from whoever made the recording. An entry is used
## only as a name below the recording's own `files/` folder, given by
## `recordingPathName`, which is the one place that decides what a listed
## path stands for. Nothing is read from or written to a path the list
## names, and nothing in a recording widens what is read: a file is read only
## below the recording's own folder.
##
## The procs here that read or write a file in a recording check every folder
## on the way from the recording's folder, which is the caller's and is not
## checked itself: a link there is never followed, and only a plain file is
## read. A file the recording already has is never replaced.
##
## Reading sources from the disk is for an own record run only
## (`storeOwnRecordingSources`), whose path list this process's recorder has
## just written. The own-run callers name the paths they copy with
## `absoluteAsName = true` and `resolveDotParts = true` whatever
## `AbsolutePathsAsNames` says, because those paths come from the run, not
## from a recording: `storeOwnRecordingSources`, `nim_sources` and `ct
## host`'s copy of the sources beside a `.ct` the user named.

import ../utilities/ct_output
import std/[json, os, strutils, tables]

import trace_container
import ../../common/recording_names
export isPlainFile, recording_names

proc noLinkOnTheWay(root, rel: string): bool =
  ## Whether no part of `rel` below `root` is a link, the last one included.
  ## The walk ends at the first part that does not exist.
  var at = root
  for part in rel.split('/'):
    if part.len == 0:
      continue
    at = at / part
    if symlinkExists(at):
      return false
    if not (fileExists(at) or dirExists(at)):
      return true
  true

proc plainFileBelow*(root, name: string): string =
  ## `root/<name>` when `name` is not empty and that is a plain file reached
  ## through no link; `""` otherwise.
  if name.len == 0:
    return ""
  let path = root / name
  if noLinkOnTheWay(root, name) and isPlainFile(path): path else: ""

proc recordingFileOf*(recordingDir, name: string): string =
  ## The recording's own copy of `name`, `recordingDir/files/<name>`, when it
  ## has one (`plainFileBelow`); `""` otherwise.
  if name.len == 0: ""
  else: plainFileBelow(recordingDir, RecordingFilesFolder & "/" & name)

proc newRecordingFile*(recordingDir, name: string): string =
  ## Where a new file `files/<name>` may be written in `recordingDir`, with
  ## its folders made; `""` when `name` is empty, a part on the way is a link
  ## or a file, or the recording has something by that name already, which
  ## is never replaced.
  if name.len == 0:
    return ""
  let rel = RecordingFilesFolder & "/" & name
  let target = recordingDir / rel
  if not noLinkOnTheWay(recordingDir, rel) or symlinkExists(target) or
      fileExists(target) or dirExists(target):
    return ""
  try:
    createDir(target.parentDir)
  except CatchableError:
    return ""
  # Made from parts that were checked above; checked again once they exist.
  if not noLinkOnTheWay(recordingDir, rel):
    return ""
  target

proc writeRecordingFile*(recordingDir, name, bytes: string): bool =
  ## Write `bytes` as the new file `files/<name>` (`newRecordingFile`);
  ## whether it was written.
  let target = newRecordingFile(recordingDir, name)
  if target.len == 0:
    return false
  writeFile(target, bytes)
  true

proc copyPlainFile*(source, dest: string): bool =
  ## Copy `source` to `dest` when `source` is a plain file and nothing is at
  ## `dest` yet, a link included; whether it was copied. For a recording's
  ## files beside `files/` (`symbols.json`, the container, its sidecars).
  if not isPlainFile(source) or symlinkExists(dest) or fileExists(dest) or
      dirExists(dest):
    return false
  copyFile(source, dest)
  true

proc copyRecordingTree*(source, dest: string) =
  ## Copy the folders and plain files below `source` into `dest`, which is
  ## made when missing. A link, or anything that is neither a plain file nor
  ## a folder, is left out with a warning, and so is a name that is a link
  ## in `dest`; a file `dest` has already is kept, never replaced. `source`
  ## itself must not be a link.
  if symlinkExists(source):
    outputLine "warning: left out the link ", source
    return
  createDir(dest)
  for kind, path in walkDir(source):
    let to = dest / path.extractFilename
    if symlinkExists(to):
      outputLine "warning: left out ", path, ": a link is in its place"
      continue
    case kind
    of pcDir:
      if fileExists(to):
        outputLine "warning: left out ", path, ": a file is in its place"
      else:
        copyRecordingTree(path, to)
    of pcFile:
      if fileExists(to) or dirExists(to):
        discard # a file the destination has already is kept
      elif isPlainFile(path):
        copyFile(path, to)
      else:
        outputLine "warning: left out ", path, ": not a plain file"
    of pcLinkToFile, pcLinkToDir:
      outputLine "warning: left out the link ", path

proc writeListFile*(path, text: string) =
  ## Write a list the recording keeps beside `files/` (`paths.json`,
  ## `trace_paths.json`): a link in its place is removed first, so the
  ## write stays in the recording's folder.
  if symlinkExists(path):
    removeFile(path)
  writeFile(path, text)

proc readPathList(path: string): seq[string] =
  let doc = parseJson(readFile(path))
  if doc.kind == JArray:
    for node in doc:
      result.add(if node.kind == JString: node.getStr() else: "")

proc hasDotDotPart(raw: string): bool =
  ".." in raw.replace('\\', '/').split('/')

proc unresolvedSpelling(raw: string): string =
  ## `raw` as text with its `..` parts kept, `.` and empty parts dropped:
  ## `a/../x.c` and `x.c` have one name, but on the machine that recorded
  ## them `a` may be a link, so they may be two files.
  for part in raw.replace('\\', '/').split('/'):
    if part.len > 0 and part != ".":
      if result.len > 0: result.add '/'
      result.add part

proc rootSpelling(raw: string): string =
  ## The root of an absolute path as it is spelt, its drive letter in upper
  ## case: `/`, `//` (UNC), `C:/`, `C:`.
  let path = raw.replace('\\', '/')
  var i = 0
  if path.isDrivePrefix:
    result.add path[0].toUpperAscii
    result.add ':'
    i = 2
  while i < path.len and path[i] == '/':
    result.add '/'
    inc i

type ListedPayload = object
  name: string
    ## The name `paths.json` keeps; `""` when it keeps none.
  spelling: string
    ## Which path the name stands for: two entries with one name and two
    ## spellings are two files that would show one text.

proc listedPayloadName(recordingDir, recordingRoot, raw: string): ListedPayload =
  ## The name `paths.json` keeps for `raw`: its name below `files/` when the
  ## recording has that file there, or carries it below its own folder
  ## (`RecordingName.inFolder`; it is then copied into `files/`); `""`
  ## otherwise.
  let listed = recordingName(raw, recordingRoot = recordingRoot)
  let name = listed.name
  if name.len == 0:
    return
  # The event stream a list names, by any path that is not refused, is the
  # recording's own one beside `files/`.
  let fileName = name.extractFilename
  if fileName in MATERIALIZED_TRACE_EVENT_FILES and
      plainFileBelow(recordingDir, fileName).len > 0:
    return ListedPayload(name: fileName, spelling: "")
  # A name below the recording's folder spelt with its `files/` already
  # names the payload.
  # The name is tried as it is first: a recording may keep a source
  # recorded at `/files/x.c` as `files/files/x.c`.
  let payload =
    if listed.inFolder and name.startsWith(RecordingFilesFolder & "/") and
        recordingFileOf(recordingDir, name).len == 0:
      name[RecordingFilesFolder.len + 1 .. ^1]
    else:
      name
  if payload.len == 0:
    return
  # A name below the recording's folder, or an absolute path spelt with its
  # root: `/a/x.c`, `C:\a\x.c` and `a/x.c` all name `files/a/x.c`, and
  # are three files.
  let spelling =
    if hasDotDotPart(raw):
      (if listed.inFolder: "in-dot:" else: "abs-dot:") & rootSpelling(raw) &
        unresolvedSpelling(raw)
    elif listed.inFolder: "in:" & payload
    else: "abs:" & rootSpelling(raw) & payload
  if recordingFileOf(recordingDir, payload).len > 0:
    return ListedPayload(name: payload, spelling: spelling)
  if listed.inFolder:
    let carried = plainFileBelow(recordingDir, name)
    if carried.len > 0:
      let target = newRecordingFile(recordingDir, payload)
      if target.len > 0:
        copyFile(carried, target)
        return ListedPayload(name: payload, spelling: spelling)

proc listedNames(recordingDir, recordingRoot: string;
                 rawPaths: seq[string]): seq[string]

proc normalizeRecordingPathList*(recordingDir: string; recordingRoot = "") =
  ## Rewrite the recording's path list, `paths.json`, or the materialized
  ## layout's `trace_paths.json` when there is no `paths.json`, so that each
  ## entry is the name of its file below `files/` (`listedPayloadName`), or
  ## `""` for an entry the recording has no file for or that is refused.
  ## Two entries that are different paths but have one name below `files/`
  ## (`/a/x.c` and `a/x.c`, or `a/../x.c` and `x.c`) would show one file's
  ## text for the other: the first keeps the name, and a later one is `""`,
  ## with a warning that names both. Entries keep their places. Both names
  ## are written when the recording has the second list; with neither, or
  ## with a list that cannot be read, an empty one.
  ##
  ## `recordingRoot` is the folder the recording was read from when it is
  ## not `recordingDir` itself (a copy): an absolute entry below it names a
  ## file of the copy.
  let canonical = recordingDir / "paths.json"
  let legacy = recordingDir / "trace_paths.json"
  let listFile =
    if isPlainFile(canonical): canonical
    elif isPlainFile(legacy): legacy
    else: ""
  if listFile.len == 0:
    writeListFile(canonical, "[]")
    return
  var rawPaths: seq[string]
  try:
    rawPaths = readPathList(listFile)
  except CatchableError as e:
    # A list that is not read lists nothing: no entry of it is shown.
    outputLine "warning: could not read the recording's path list: ", e.msg
    writeListFile(canonical, "[]")
    if symlinkExists(legacy) or fileExists(legacy):
      writeListFile(legacy, "[]")
    return
  let text = $(%listedNames(recordingDir, recordingRoot, rawPaths))
  writeListFile(canonical, text)
  if symlinkExists(legacy) or fileExists(legacy):
    writeListFile(legacy, text)

proc listedNames(recordingDir, recordingRoot: string;
                 rawPaths: seq[string]): seq[string] =
  ## The names `normalizeRecordingPathList` keeps for `rawPaths`, place by
  ## place, with its warnings.
  var names: seq[string] = @[]
  var refused = 0
  var spelt = initTable[string, (string, string)]()  # name -> (spelling, raw)
  for raw in rawPaths:
    var listed =
      if raw.len == 0: ListedPayload()
      else: listedPayloadName(recordingDir,
        if recordingRoot.len > 0: recordingRoot else: recordingDir, raw)
    if listed.name.len > 0 and listed.spelling.len > 0:
      if listed.name in spelt:
        let (spelling, first) = spelt[listed.name]
        if spelling != listed.spelling:
          outputLine "warning: the recording lists ", raw, " and ", first,
            ", which have one name in its files/ folder; only ", first,
            " is shown from it"
          listed = ListedPayload()
      else:
        spelt[listed.name] = (listed.spelling, raw)
    if listed.name.len == 0 and raw.len > 0:
      inc refused
    names.add listed.name
  if refused > 0:
    outputLine "warning: ", refused, " of the recording's ", rawPaths.len,
      " source paths have no file in its files/ folder; their source is not shown"
  names

proc readListOf(folder: string): tuple[found: bool, paths: seq[string]] =
  ## The path list of the recording in `folder` (`paths.json`, else
  ## `trace_paths.json`), if it has one that can be read.
  for name in ["paths.json", "trace_paths.json"]:
    if isPlainFile(folder / name):
      try:
        return (true, readPathList(folder / name))
      except CatchableError:
        return (false, @[])
  (false, @[])

proc fillRecordingPathList*(recordingDir, sourceFolder: string;
                            recordingRoot = "") =
  ## The same recording imported again into `recordingDir`, which has its
  ## list already: a file that list names keeps its name; an entry it has no
  ## file for (`""`), or does not have (a shorter list), takes the name the
  ## recording in `sourceFolder` now gives it, unless the list names that
  ## file already. A missing or unreadable list in `sourceFolder` changes
  ## nothing.
  let stored = readListOf(recordingDir)
  let incoming = readListOf(sourceFolder)
  if not stored.found or not incoming.found:
    return
  let names = listedNames(recordingDir,
    if recordingRoot.len > 0: recordingRoot else: recordingDir,
    incoming.paths)
  # The stored list as names (one an older build wrote may hold the paths
  # themselves), then filled entry by entry: an entry the stored list lacks
  # or has no file for takes the incoming name, unless it is listed already.
  var merged = listedNames(recordingDir, recordingDir, stored.paths)
  for i in 0 ..< names.len:
    if names[i].len == 0 or names[i] in merged:
      continue
    if i < merged.len:
      if merged[i].len == 0:
        merged[i] = names[i]
    else:
      while merged.len < i:
        merged.add ""
      merged.add names[i]
  let text = $(%merged)
  writeListFile(recordingDir / "paths.json", text)
  let legacy = recordingDir / "trace_paths.json"
  if symlinkExists(legacy) or fileExists(legacy):
    writeListFile(legacy, text)

proc writePayloadAliases*(recordingDir, payloadPath: string) =
  ## Copy `payloadPath` to `files/<name>` for each entry of the recording's
  ## `paths.json` with the same file name, `name` being the entry's
  ## `recordingPathName`. An entry that is refused gets no copy, and a file
  ## the recording has is never replaced.
  let listFile = recordingDir / "paths.json"
  if not isPlainFile(listFile) or not isPlainFile(payloadPath):
    return
  var rawPaths: seq[string]
  try:
    rawPaths = readPathList(listFile)
  except CatchableError as e:
    outputLine "warning: could not read the recording's path list: ", e.msg
    return
  let payloadFileName = payloadPath.extractFilename
  for raw in rawPaths:
    if raw.replace('\\', '/').extractFilename != payloadFileName:
      continue
    let target = newRecordingFile(recordingDir, recordingPathName(raw))
    if target.len > 0:
      copyFile(payloadPath, target)

proc storeOwnRecordingSources*(paths: seq[string];
                               recordingDir, workdir: string;
                               projectFolderToo = false) =
  ## Copy the sources an own record run read into the recording's `files/`,
  ## each at its `recordingPathName` with an absolute path standing for its
  ## name. Only for a recording this process's recorder has just written:
  ## the paths are read from the disk, a relative one below `workdir`.
  ##
  ## `projectFolderToo` also copies every plain file of the folder above
  ## the shortest listed folder (its parent when that is `src`): a project's
  ## manifest beside its sources.
  var sources: seq[(string, string)] = @[]  # (where it is read, its name)
  var shortest = ""
  for path in paths:
    let name = recordingName(path, absoluteAsName = true,
                             resolveDotParts = true).name
    if name.len == 0:
      if path.len > 0:
        outputLine "warning: not copying the source ", path, " into the recording"
      continue
    let source =
      if isAbsoluteRecordingPath(path) or workdir.len == 0: path
      else: workdir / name
    sources.add (source, name)
    if isAbsoluteRecordingPath(source):
      let folder = source.parentDir
      if shortest.len == 0 or shortest.len > folder.len and
          shortest.startsWith(folder):
        shortest = folder
  if projectFolderToo and shortest.len > 0:
    let project =
      if shortest.lastPathPart == "src": shortest.parentDir else: shortest
    for kind, path in walkDir(project):
      if kind == pcFile:
        let name = recordingName(path, absoluteAsName = true,
                                 resolveDotParts = true).name
        if name.len > 0:
          sources.add (path, name)
  for (source, name) in sources:
    # The file the run read, through a link if it was one; a pipe or a
    # device is not copied (a read of it may never end).
    let plain =
      try:
        let info = getFileInfo(source, followSymlink = true)
        info.kind == pcFile and not info.isSpecial
      except OSError: false
    if not plain:
      continue
    let target = newRecordingFile(recordingDir, name)
    if target.len == 0:
      continue
    try:
      copyFile(source, target)
    except CatchableError as e:
      outputLine "warning: could not copy the source ", source,
        " into the recording: ", e.msg
