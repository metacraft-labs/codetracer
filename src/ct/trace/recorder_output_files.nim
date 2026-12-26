## recorder_output_files — what a recorder run left on disk. Native only: it
## reads file times, which the JavaScript target has no way to do, so it is
## kept out of the pure `recorder_output` that the main process imports.

import std/[os, times]

proc writtenSince*(path: string; start: Time): bool =
  ## Whether `path` was last written at or after `start`, less one second for
  ## a file system whose times are coarser than the clock: the output of a
  ## run that began then, not a file that was there before it.
  try:
    getLastModificationTime(path) >= start - initDuration(seconds = 1)
  except OSError:
    false
