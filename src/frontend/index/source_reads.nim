## Whether the files a recording names are read where they are.
##
## A recording is read from its own copies (`files/`), except one the record
## command registered on this machine, in the folder it is in now
## (`Trace.ownRecording`): its sources may be read where it read them, for
## display on this desktop only. Under `ct host` (the `server` build) a
## recording never causes such a read.

import ../types

proc readsNamedFiles*(trace: Trace): bool =
  ## Whether the sources `trace` names may be read where they are.
  when defined(server):
    false
  else:
    not trace.isNil and trace.ownRecording
