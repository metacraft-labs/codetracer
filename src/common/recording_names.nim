## What a path from a recording names: the one rule (`recordingName`),
## shared by the code that writes a recording's `files/` folder
## (`ct/trace/recording_paths`) and the readers that look a source up in it
## (`trace_source_paths`). Text only: no file is looked at, so it is the same
## on every backend.

import std/strutils

const
  RecordingFilesFolder* = "files"
    ## The folder below a recording that holds its sources.
  AbsolutePathsAsNames* = true
    ## Whether an absolute path in a recording's path list stands for a name
    ## below `files/`: the path with its root dropped, which is where a
    ## recording keeps the source it read at that path. When false, an
    ## absolute path from a recording is refused, like a `..` component.
  ResolveDotPartsOfRecordings* = true
    ## Whether a `..` part of a path from a recording is resolved as text
    ## (`recordingName`'s `resolveDotParts`): taking away the part before it,
    ## refused when no part is left before it, without a look at the disk;
    ## the name is then one below `files/` like any other, and a file there
    ## is never replaced. When false, a path from a recording with a `..`
    ## part is refused.

proc isDrivePrefix*(path: string): bool =
  ## Whether `path` starts with a drive (`C:`).
  path.len >= 2 and path[0] in Letters and path[1] == ':'

proc isAbsoluteRecordingPath*(path: string): bool =
  ## Whether `path` is absolute on any OS a recording is made on: it starts
  ## with a separator (`/a`, `\a`, a UNC path `\\host\share\a`) or with a
  ## drive (`C:\a`, `C:/a`, and the drive-relative `C:a`).
  (path.len > 0 and path[0] in {'/', '\\'}) or path.isDrivePrefix

type
  RecordingName* = object
    ## What a path from a recording's path list stands for.
    name*: string
      ## Its name, with `/` between its parts; `""` when it is refused.
    inFolder*: bool
      ## Whether `name` is also below the recording's own folder, where the
      ## recording may carry the file beside `files/`: a relative path, or
      ## an absolute one below the folder the recording was read from.

proc normalizedRoot(path: string): string =
  path.replace('\\', '/').strip(leading = false, trailing = true, chars = {'/'})

proc recordingName*(raw: string;
                    absoluteAsName = AbsolutePathsAsNames;
                    recordingRoot = "";
                    resolveDotParts = ResolveDotPartsOfRecordings): RecordingName =
  ## What `raw`, a path from a recording's path list, stands for: a name
  ## below the recording's `files/` folder, and, for `inFolder`, below the
  ## recording's own folder. The one place that decides it.
  ##
  ## `\` and `/` are both separators, whichever OS made the recording and
  ## whichever reads it. `.` and empty parts are dropped. Refused: an empty
  ## path, one with a NUL byte, one with a `..` part that
  ## `resolveDotParts` does not resolve (below), one whose name
  ## is empty, and an absolute path (`isAbsoluteRecordingPath`) unless
  ## `absoluteAsName`. With `absoluteAsName`, an absolute path below
  ## `recordingRoot` (the folder the recording was read from, as spelt in
  ## its list) stands for the rest of it, `inFolder`; any other absolute
  ## path stands for itself with its root dropped: `/a/b` is `a/b`, `C:\a\b`
  ## is `a/b` and `\\host\share\a` is `host/share/a`.
  ##
  ## With `resolveDotParts` (always for a path an own record run read; for
  ## one from a recording only as `ResolveDotPartsOfRecordings` says) a `..`
  ## part takes away the part before it, as text, and one with no part left
  ## before it is refused, so the name has no `..` either way
  ## (`/p/app/../lib/a.py` is `p/lib/a.py`).
  ##
  ## The path is text here and nothing else: no file is looked up at it.
  if raw.len == 0 or '\0' in raw:
    return
  var path = raw.replace('\\', '/')
  var inFolder = true
  if isAbsoluteRecordingPath(path):
    if not absoluteAsName:
      return
    let root = normalizedRoot(recordingRoot)
    if root.len > 0 and isAbsoluteRecordingPath(root) and
        path.startsWith(root & "/"):
      path = path[root.len + 1 .. ^1]
    else:
      inFolder = false
      if path.isDrivePrefix:
        path = path[2 .. ^1]
  var parts: seq[string] = @[]
  for part in path.split('/'):
    if part == "..":
      if not resolveDotParts or parts.len == 0:
        return RecordingName()
      parts.setLen(parts.len - 1)
    elif part.len > 0 and part != ".":
      parts.add part
  if parts.len == 0 or parts[0].isDrivePrefix:
    # `/C:/a`: a drive inside the name is a root on Windows.
    return RecordingName()
  RecordingName(name: parts.join("/"), inFolder: inFolder)

proc recordingPathName*(raw: string;
                        absoluteAsName = AbsolutePathsAsNames): string =
  ## The name below a recording's `files/` folder that `raw` stands for, or
  ## `""` when it is refused: `recordingName(raw, absoluteAsName).name`.
  recordingName(raw, absoluteAsName).name
