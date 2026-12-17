## CodeTracer CI panel (`Content.CI`) and read-only virtual CI log editor tab
## (`Content.CiLog`) — GoldenLayout mount and ViewModel bridge.
##
## Follows the `ui/test_results.nim` pattern: all state lives in the headless
## `CiPanelVM` and `EditorVM.virtualFiles`, and both panels render purely
## through IsoNim's `WebRenderer` (`isonim_ci_panel_view`, `isonim_ci_log_tab_view`).

import std/[strutils, tables]
import
  ui_imports,
  session_viewmodels,
  ../[ types, utils, communication ]

from isonim/core/owner import onCleanup
from isonim/core/signals import val, `val=`
from isonim/web/dom_api import nil
from ./pane_host_lookup import tabOfPaneHost
import isonim/web/web_renderer
import ../viewmodel/page_lifetime
import ./panel_host
from ../viewmodel/session_vm import SessionViewModel
from ../viewmodel/backend/mock_backend import newMockBackendService, toBackendService
from ../viewmodel/store/replay_data_store import createReplayDataStore
from ../viewmodel/viewmodels/editor_vm import EditorVM, createEditorVM
from ../viewmodel/viewmodels/virtual_file_model import ciRunLogUri, ciProcessLogUri
from ../viewmodel/viewmodels/ci_panel_vm import
  CiPanelVM, createCiPanelVM, attachEditorVM, setPanelWidth
import ../viewmodel/views/isonim_ci_panel_view
import ../viewmodel/views/isonim_ci_log_tab_view

var ciPanelVMInstance*: CiPanelVM
var hostInstallers: seq[proc(vm: CiPanelVM)]
var installedVMs: seq[CiPanelVM]
var ciLogTabTitles = initTable[string, string]()
var fallbackEditorVM: EditorVM = nil

proc ensureFallbackEditorVM(): EditorVM =
  if fallbackEditorVM.isNil:
    fallbackEditorVM = createPageLived(proc(): EditorVM =
      let backend = newMockBackendService(autoRespond = false).toBackendService()
      createEditorVM(createReplayDataStore(backend)))
  fallbackEditorVM

proc ciLogTabTitle*(uri: string): string =
  ## Human-readable tab title for a `Content.CiLog` virtual file tab.
  if ciLogTabTitles.hasKey(uri):
    return ciLogTabTitles[uri]
  if uri.startsWith("ct-ci://"):
    let rest = uri[8 .. ^1]
    return "CI: " & rest
  "CI Log"

proc openCiLogEditorTab*(uri, title: string) =
  ## Open (or focus) a read-only `Content.CiLog` virtual-file tab inside the
  ## main editor stack keyed by `uri` (`ct-ci://run/<id>/log` or
  ## `ct-ci://run/<id>/process/<pid>/log`).
  if title.len > 0:
    ciLogTabTitles[uri] = title
  if data.isNil or data.sessions.len == 0:
    return
  let newId = data.generateId(Content.CiLog)
  data.openLayoutTab(Content.CiLog, newId, isEditor = true, path = cstring(uri))

proc installDefaultLogOpener(vm: CiPanelVM) =
  if vm.isNil:
    return
  if vm.onOpenLog.val.isNil:
    vm.onOpenLog.val = proc(runId: string) =
      let uri = ciRunLogUri(runId)
      openCiLogEditorTab(uri, "CI Log: " & runId[0 .. min(7, max(0, runId.len - 1))])
  if vm.onOpenProcessLog.val.isNil:
    vm.onOpenProcessLog.val = proc(runId: string, pid: int) =
      let uri = ciProcessLogUri(runId, pid)
      openCiLogEditorTab(uri, "CI PID " & $pid & " Log")

proc applyHostInstallers(vm: CiPanelVM) =
  if vm.isNil or vm in installedVMs:
    return
  installedVMs.add vm
  installDefaultLogOpener(vm)
  for install in hostInstallers:
    install(vm)

proc bindCiPanelVM*(vm: CiPanelVM) =
  if vm.isNil or vm == ciPanelVMInstance:
    return
  ciPanelVMInstance = vm
  applyHostInstallers(vm)

proc onEachCiPanelVM*(install: proc(vm: CiPanelVM)) =
  hostInstallers.add install
  for vm in installedVMs:
    install(vm)
  if not ciPanelVMInstance.isNil and ciPanelVMInstance notin installedVMs:
    applyHostInstallers(ciPanelVMInstance)

proc forgetCiPanelVM*(vm: CiPanelVM) =
  if vm.isNil:
    return
  var kept: seq[CiPanelVM] = @[]
  for installed in installedVMs:
    if installed != vm:
      kept.add installed
  installedVMs = kept
  if ciPanelVMInstance == vm:
    ciPanelVMInstance = nil

proc initCiPanelVM*() =
  if data.sessions.len == 0:
    if ciPanelVMInstance.isNil:
      ciPanelVMInstance = createPageLived(proc(): CiPanelVM =
        createCiPanelVM(ensureFallbackEditorVM()))
      applyHostInstallers(ciPanelVMInstance)
    return
  let vm = ciPanelVMOf(data.activeSession)
  if vm.editorVM.isNil:
    let sessVm = sessionVMOf(data.activeSession)
    if not sessVm.isNil and not sessVm.editorVM.isNil:
      vm.attachEditorVM(sessVm.editorVM)
    else:
      vm.attachEditorVM(ensureFallbackEditorVM())
  bindCiPanelVM(vm)

proc ciPanelVMForHost*(host: dom_api.Element; session: SessionViewModel = nil): CiPanelVM =
  let tab = tabOfPaneHost(host)
  if tab >= 0 and tab < data.sessions.len:
    result = ciPanelVMOf(data.sessions[tab])
    if result.editorVM.isNil:
      if not session.isNil and not session.editorVM.isNil:
        result.attachEditorVM(session.editorVM)
      else:
        let sessVm = sessionVMOf(data.sessions[tab])
        if not sessVm.isNil and not sessVm.editorVM.isNil:
          result.attachEditorVM(sessVm.editorVM)
        else:
          result.attachEditorVM(ensureFallbackEditorVM())
    applyHostInstallers(result)
  else:
    initCiPanelVM()
    result = ciPanelVMInstance
    if not result.isNil and result.editorVM.isNil and not session.isNil and not session.editorVM.isNil:
      result.attachEditorVM(session.editorVM)

proc editorVMForLogHost(host: dom_api.Element; session: SessionViewModel): EditorVM =
  let ciVm = ciPanelVMForHost(host, session)
  if not ciVm.isNil and not ciVm.editorVM.isNil:
    return ciVm.editorVM
  if not session.isNil and not session.editorVM.isNil:
    return session.editorVM
  ensureFallbackEditorVM()

proc ciLogComponentForHost(host: dom_api.Element): CiLogTabComponent =
  let cid = panelHostComponentId(host)
  let comp = data.hostTabComponent(host, Content.CiLog, cid)
  if comp.isNil: nil else: CiLogTabComponent(comp)

proc observeHostWidth(host: dom_api.Element; cb: proc(w: int)): proc() =
  var stopFn: proc() = proc() = discard
  {.emit: """
    (function(el, onWidth) {
      if (!el) return;
      var emit = function() {
        var w = Math.round(el.clientWidth || (el.getBoundingClientRect ? el.getBoundingClientRect().width : 0) || 0);
        if (w > 0) onWidth(w);
      };
      emit();
      if (typeof ResizeObserver !== 'undefined') {
        var ro = new ResizeObserver(function() { emit(); });
        ro.observe(el);
        `stopFn` = function() { ro.disconnect(); };
      }
    })(`host`, `cb`);
  """.}
  stopFn

# Mount the narrow-sidebar CI panel into its GoldenLayout / native-dock container.
setPanelRenderer(Content.CI,
  proc(r: WebRenderer; host: dom_api.Element;
       session: SessionViewModel): dom_api.Element =
    renderCiPanel[WebRenderer, dom_api.Element](r,
      ciPanelVMForHost(host, session)))

setPanelDecorator(Content.CI,
  proc(host: dom_api.Element; session: SessionViewModel) =
    let vm = ciPanelVMForHost(host, session)
    let stop = observeHostWidth(host, proc(w: int) =
      if not vm.isNil:
        vm.setPanelWidth(w))
    onCleanup proc() =
      stop())

# Mount read-only virtual-file CI log tabs in the main editor stack.
setPanelRenderer(Content.CiLog,
  proc(r: WebRenderer; host: dom_api.Element;
       session: SessionViewModel): dom_api.Element =
    let comp = ciLogComponentForHost(host)
    let uri = if not comp.isNil and not comp.logUri.isNil: $comp.logUri else: ""
    renderCiLogTab[WebRenderer, dom_api.Element](r,
      editorVMForLogHost(host, session), uri))

method register*(self: CIComponent, api: MediatorWithSubscribers) =
  self.api = api
  initCiPanelVM()

method register*(self: CiLogTabComponent, api: MediatorWithSubscribers) =
  self.api = api
  initCiPanelVM()
