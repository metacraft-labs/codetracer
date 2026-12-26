## Which of a recordings directory's entries are own recordings, for the
## tools that read sources at their recorded paths only for those.

import std/os
from ../../common/trace_index import isOwnRecordingFolder
import trace_kind

proc ownRecordingFolders*(recordingsDir: string;
                          entries: openArray[RecordingSurveyEntry];
                          test = false): seq[string] =
  ## The materialized recordings among `entries` that `ct record` made on
  ## this machine (`isOwnRecordingFolder`), each as its folder with every
  ## link resolved: the collector compares the folders it reads with these,
  ## so a link changed in between names another folder. A folder the index
  ## cannot answer for is left out.
  for entry in entries:
    if entry.kind != ctkMaterialized:
      continue
    var folder = ""
    try:
      folder = expandFilename(recordingsDir / entry.name)
    except OSError:
      continue
    var own = false
    try:
      own = isOwnRecordingFolder(folder, test)
    except CatchableError:
      own = false
    if own:
      result.add folder
