## viewmodel/host/calltrace_view_mode.nim — where the native hosts (the
## terminal and the GPUI window) remember the Call Trace's Physical / Logical
## choice (`CalltraceVM.viewMode`), so the next session and the next pane open
## in the mode the user last chose (Call-Trace-Pane.md, DM-AREQ8).
##
## One small document in the native state root (`native_state.nativeStateRoot`,
## so `CODETRACER_HOME` / `CODETRACER_TUI_LAYOUT_DIR` relocate it like every
## other preference), written through `native_state.writeStaged`. The desktop
## keeps the same choice in its local storage (`ui/calltrace`).
##
## Native-only: it reads and writes a file.

when defined(js):
  {.error: "calltrace_view_mode.nim is native-only".}

import std/[json, os]

import isonim/core/signals

import ../headless_session
import ../store/types
import ../viewmodels/calltrace_vm
import ./native_state

const CalltraceViewModeFileName* = "calltrace-view-mode.json"
  ## `{"mode": "physical" | "logical"}` beside the layout and keymap
  ## preferences.

proc calltraceViewModePath*(): string =
  nativeStateRoot() / CalltraceViewModeFileName

proc readCalltraceViewMode*(): CallTraceViewMode =
  ## The remembered mode; Physical when nothing (or nothing readable) is
  ## remembered.
  let path = calltraceViewModePath()
  try:
    if not fileExists(path):
      return ctmPhysical
    let doc = parseJson(readFile(path))
    if doc.kind != JObject:
      return ctmPhysical
    parseCallTraceViewMode(doc{"mode"}.getStr(""), ctmPhysical)
  except CatchableError:
    ctmPhysical

proc writeCalltraceViewMode*(mode: CallTraceViewMode): string =
  ## Remember `mode`. Returns "" on success, else a one-line message.
  writeStaged(calltraceViewModePath(), $(%*{"mode": $mode}))

proc rememberViewMode*(vm: CalltraceVM) =
  ## Open `vm` in the remembered mode and remember every later choice.
  if vm.isNil:
    return
  vm.restoreViewMode(readCalltraceViewMode())
  vm.onViewModeChosen = proc(mode: CallTraceViewMode) =
    discard writeCalltraceViewMode(mode)

proc openCalltraceViewMode*(s: HeadlessDebugSession) =
  ## Prepare the session's Call Trace at open: the remembered Physical /
  ## Logical choice, and its persistence.
  if not s.isNil and not s.session.isNil:
    s.session.calltraceVM.rememberViewMode()
