## ui/process_tree.nim
##
## Host wiring for a multi-process session's process list (spec
## `GUI/Debugging-Features/Value-Origin-Tracking.md` §14.8).
##
## The processes of a session are shown and switched in the Call Trace
## panel header's Process Picker (`viewmodel/views/isonim_calltrace_view.nim`),
## which reads the same `SessionViewModel.processTree` and
## `activeProcessRecordingId` (`session_vm.syncCalltraceProcessPicker`). The
## standalone sidebar this module once mounted is retired.
##
## What this module still does is feed that model. The backend dispatches a
## `ct/listProcesses` DAP *event* once per session load
## (`db-backend/src/dap_server.rs::dispatch_session_load_event`) carrying one
## row per `[[trace]]` in the session's `session.toml`.
## `consumeListProcessesEvent` decodes it into `SessionViewModel.processTree`.
## Before M42 that event reached the renderer and was dropped on the floor
## because no `CtEventKind` mapped to it, so `processTree.entries` was empty in
## every real session no matter how many recordings the backend had loaded.
##
## Choosing a process calls `SessionViewModel.onSwitchProcess`, whose host
## bridge (installed by `ui_js.nim`) re-points the DAP routing thread id and
## runs the newly selected recording to its entry point so the editor and State
## Pane follow.

import std/json

import ../viewmodel/session_vm

proc consumeListProcessesEvent*(session: SessionViewModel; body: JsonNode) =
  ## Production consumer of the `ct/listProcesses` payload — the piece
  ## M42 exists to add. Accepts both the session-load event body and a
  ## request response body; the backend builds them from the same
  ## `build_ct_list_processes_response`, so one decoder serves both.
  if session.isNil:
    return
  session.applyListProcessesResponse(body)
