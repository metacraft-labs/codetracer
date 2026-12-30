## Before an upload: the program files an MCR recording names are added
## from this machine (`mcr_enrichment.enrichMcrTraceIfNeeded`) only for a
## recording the record command registered here (`Trace.ownRecording`). Any
## other is uploaded as it is, with one line saying so.

import ../utilities/ct_output
import ../../common/[trace_index, types]
import mcr_enrichment

proc enrichForUpload*(trace: Trace; noPortable = false): bool =
  ## Whether files were added to `trace`'s container. For an own recording
  ## the container is rewritten in place, and its mark then names the new
  ## container (`trace_index.updateOwnContainerStamp`).
  if not trace.ownRecording:
    if not noPortable and findCtFileInFolder(trace.outputFolder).len > 0:
      outputLine notOwnRecordingFilesMessage
    return false
  result = enrichMcrTraceIfNeeded(trace.outputFolder, noPortable)
  if result:
    updateOwnContainerStamp(trace.recordingId, trace.outputFolder, test = false)
