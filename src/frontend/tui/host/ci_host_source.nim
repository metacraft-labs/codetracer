## tui/host/ci_host_source.nim — CTFEAT-M4 (CIP-AREQ2/3). **The terminal's
## CI pane is filled from the shared `CiPanelVM`, by the same `ct ci --json`
## CLI the desktop and the GPUI window run.**
##
## The host half of the pane, as `constraints_source.nim` is the Constraints
## pane's: it owns the window's `CiPanelVM` and the `NativeCiHost` that runs
## `ct ci …` as background child processes (`viewmodel/host/native_ci_host`,
## over `viewmodels/ci_panel_bridge`), hands the app layer the value
## `views/ci_panel_pane.nim` paints (`ci_source.ciPaneModelOf`), and answers
## the pane's acts (`TuiApp.ciAct`) through the ViewModel's own actions — the
## ones the desktop's view calls on a click:
##
## * a run expands or collapses (`toggleRunExpanded`, its details loaded);
## * "open log" and a process open their `ct-ci://` log (`openRunLog`,
##   `openProcessLog`) — the terminal has no virtual-log view yet, so the
##   status line says so;
## * a trace is downloaded, imported and opened (`triggerOpenTrace`).
##
## ONE PER WINDOW. The runs are read the first time the pane is on screen,
## then polled from the loop that reads the keyboard (`tick`); `close` ends a
## command still going.

import std/options

import isonim/core/[owner, signals, computation]

import ../app/runtime
import ../app/tui_app
import ../app/views/ci_panel_pane
import ../../viewmodel/viewmodels/ci_panel_vm
import ../../viewmodel/host/native_ci_host
import ./ci_source

export native_ci_host

const
  NoCiLogViewText* =
    "the terminal has no CI log view yet; the log is read for the run"

type
  CiSource* = ref object
    vm*: CiPanelVM
    host*: NativeCiHost
    started*: bool
      ## The runs have been read once: the pane was on screen. A window that
      ## never shows the pane never runs `ct ci`.
    dispose: proc()

proc publish*(s: CiSource; rt: TuiRuntime) =
  ## Hand the app layer the pane's value. The selection and the reading
  ## position are the reader's, so a re-read keeps them.
  if s.isNil:
    return
  let had = rt.app.ci.loaded
  let selected = if had: rt.app.ci.selected else: -1
  let top = if had: rt.app.ci.scrollTop else: 0
  rt.app.ci = ciPaneModelOf(s.vm, selected, top)
  if rt.app.ci.selected >= rt.app.ci.rows.len:
    rt.app.ci.selected = -1

proc activateCiRow(s: CiSource; index: int; rowId: string): string =
  ## A row by its kind, as `isonim_ci_panel_view`'s click does. What the
  ## status line says, or "".
  let rows = s.vm.displayRows.val
  var i = index
  if i < 0 or i >= rows.len or (rowId.len > 0 and rows[i].key != rowId):
    i = -1
    for j, row in rows:
      if row.key == rowId:
        i = j
        break
  if i < 0:
    return "that CI row is no longer listed"
  let row = rows[i]
  case row.kind
  of csrkRun:
    s.vm.toggleRunExpanded(row.runId)
  of csrkOpenLogAction:
    discard s.vm.openRunLog(row.runId)
    return NoCiLogViewText
  of csrkProcess:
    if row.pid.isSome:
      discard s.vm.openProcessLog(row.runId, row.pid.get())
      return NoCiLogViewText
  of csrkTrace:
    if row.traceId.isSome:
      s.vm.triggerOpenTrace(row.runId, row.traceId.get())
  ""

proc act(s: CiSource; rt: TuiRuntime; a: CiAct): CiActResult =
  case a.kind
  of ciaRefresh:
    s.started = true
    s.vm.triggerRefresh()
  of ciaActivate:
    result.note = s.activateCiRow(a.index, a.rowId)
  let note = s.host.takeNote()
  if note.len > 0:
    result.note = "CI: " & note
  s.publish(rt)

proc newCiSource*(rt: TuiRuntime; ctBinary: NativeCiCtBinary;
                  resolveFolder: NativeCiResolveFolder;
                  openFolder: NativeCiOpenFolder): CiSource =
  ## The window's CI source, its acts installed on `rt`'s app. Nothing is
  ## run until the pane is on screen (`tick`) or `refresh`.
  result = CiSource()
  let s = result
  createRoot proc(dispose: proc()) =
    s.vm = createCiPanelVM()
    s.dispose = dispose
  s.host = newNativeCiHost(s.vm, ctBinary, resolveFolder, openFolder)
  rt.app.ciAct = proc(a: CiAct): CiActResult =
    s.act(rt, a)
  s.publish(rt)

proc refresh*(s: CiSource; rt: TuiRuntime) =
  ## Read who is signed in and the runs again (`ct ci whoami`, `ct ci runs`).
  if s.isNil:
    return
  s.started = true
  s.host.refresh()
  s.publish(rt)

proc tick*(s: CiSource; rt: TuiRuntime): bool =
  ## Start once the pane is on screen, answer the commands that ended, and
  ## say what the host has to say. Whether the pane (or the status line)
  ## changed.
  if s.isNil:
    return false
  if not s.started:
    if rt.paneAreaOf(paneCi).width <= 0:
      return false
    s.refresh(rt)
    return true
  let settled = s.host.poll()
  let note = s.host.takeNote()
  if note.len > 0:
    rt.app.notification = "CI: " & note
  if settled:
    s.publish(rt)
  settled or note.len > 0

proc close*(s: CiSource) =
  ## End a `ct ci` command still going and release the ViewModel.
  if s.isNil:
    return
  s.host.stop()
  if not s.dispose.isNil:
    s.dispose()
