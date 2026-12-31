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
##   `openProcessLog`) as a read-only document in Edit mode's editor
##   (`runtime.openReadOnlyDocument`), the desktop's read-only log tab, and
##   re-fill it when the log's lines arrive after it opened (`tick`);
## * a trace is downloaded, imported and opened (`triggerOpenTrace`).
##
## ONE PER WINDOW. The runs are read the first time the pane is on screen,
## then polled from the loop that reads the keyboard (`tick`); `close` ends a
## command still going.

import std/[options, tables]

import isonim/core/[owner, signals, computation]

import ../app/runtime
import ../app/tui_app
import ../app/views/ci_panel_pane
import ../../viewmodel/viewmodels/ci_panel_vm
import ../../viewmodel/viewmodels/virtual_file_model
import ../../viewmodel/host/native_ci_host
import ./ci_source

export native_ci_host

type
  CiOpenLog* = object
    ## A CI log the reader opened in the editor: which run, and which
    ## process's lines (none for the whole run's).
    uri*: string
    runId*: string
    pid*: Option[int]

  CiSource* = ref object
    vm*: CiPanelVM
    host*: NativeCiHost
    started*: bool
      ## The runs have been read once: the pane was on screen. A window that
      ## never shows the pane never runs `ct ci`.
    openLogs*: seq[CiOpenLog]
      ## The logs opened in the editor, re-filled as their lines arrive.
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

proc logTextOf(s: CiSource; log: CiOpenLog): string =
  ## The log's text as the editor shows it: the run's lines, or the one
  ## process's (`openProcessLog`'s filter), without their ANSI codes.
  var tab = VirtualFileTab(uri: log.uri, runId: log.runId, pid: log.pid)
  for ln in s.vm.runLogs.val.getOrDefault(log.runId, @[]):
    if log.pid.isNone or ln.pid == log.pid:
      tab.lines.add ln
  tab.plainContent

proc openLog(s: CiSource; rt: TuiRuntime; tab: VirtualFileTab): string =
  ## `tab`, just opened on the ViewModel, in the editor. What the status
  ## line says, or "".
  let log = CiOpenLog(uri: tab.uri, runId: tab.runId, pid: tab.pid)
  result = rt.openReadOnlyDocument(tab.uri, s.logTextOf(log))
  if result.len > 0:
    return                     # not opened (Debug mode): nothing to re-fill
  for o in s.openLogs:
    if o.uri == log.uri:
      return
  s.openLogs.add log

proc refillOpenLogs(s: CiSource; rt: TuiRuntime): bool =
  ## Every log open in the editor re-filled from the lines now held for its
  ## run. Whether one changed. A log whose buffer was closed is forgotten.
  var kept: seq[CiOpenLog] = @[]
  for log in s.openLogs:
    if not rt.isDocumentOpen(log.uri):
      continue
    kept.add log
    if rt.refreshReadOnlyDocument(log.uri, s.logTextOf(log)):
      result = true
  s.openLogs = kept

proc activateCiRow(s: CiSource; rt: TuiRuntime; index: int;
                   rowId: string): string =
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
    return s.openLog(rt, s.vm.openRunLog(row.runId))
  of csrkProcess:
    if row.pid.isSome:
      return s.openLog(rt, s.vm.openProcessLog(row.runId, row.pid.get()))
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
    result.note = s.activateCiRow(rt, a.index, a.rowId)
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
  var refilled = false
  if settled:
    s.publish(rt)
    refilled = s.refillOpenLogs(rt)
  settled or refilled or note.len > 0

proc close*(s: CiSource) =
  ## End a `ct ci` command still going and release the ViewModel.
  if s.isNil:
    return
  s.host.stop()
  if not s.dispose.isNil:
    s.dispose()
