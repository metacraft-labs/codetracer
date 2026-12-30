## Reading a file of the recording's own folder from disk, for the TUI's
## Generated C window: a path is read only when it is a file inside the
## recording's folder once every link on its way is resolved. On Windows,
## where that resolves no link, a path through one is not read.

import std/[os, strutils]

proc readInsideTrace*(tracePath, path: string;
                      fallback: tuple[ok: bool, text, message: string]):
    tuple[ok: bool, text, message: string] =
  ## `path` read from disk when, with every link resolved, it is a file inside
  ## the recording's folder (itself resolved the same way), else `fallback`,
  ## what the source provider answered. A link inside the folder that points
  ## out of it is not followed out.
  var root, full: string
  try:
    root = expandFilename(tracePath)
    full = expandFilename(path)
  except OSError:
    return fallback
  if not full.startsWith(root & DirSep) or not fileExists(full):
    return fallback
  when defined(windows):
    # `expandFilename` resolves no link or junction here: a path through
    # one, below the recording's folder, is not read.
    var below = full
    while below.len > root.len:
      if symlinkExists(below):
        return fallback
      below = parentDir(below)
  try:
    (true, readFile(full), "")
  except IOError, OSError:
    fallback
