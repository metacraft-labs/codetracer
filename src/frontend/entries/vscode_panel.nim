## entries/vscode_panel.nim — one CodeTracer panel in a VS Code webview.
##
## Shared-DOM-Front-Ends D5: the webview side of the extension. The webview's
## HTML names the panel (`<body data-ct-panel="state">`) and loads this
## module and the design-system CSS — nothing else. The module builds a
## MIRROR of the session the extension host owns (`sync/mirror_session`,
## over `sync/webview_transport`) and renders that panel's one view over the
## mirror's ViewModel. A user action in the view runs on the host's primary
## ViewModel (`relayActions`), and its outcome arrives as the primary's next
## batch, so every panel shows the same revision of the session (D2).
##
## It imports none of `ui_js.nim`, `types.Data`, `renderer.nim`, Monaco or
## jQuery; codetracer's `renderer-extension-build` lane asserts that of the
## bundle.
##
## The panels: `state`, `calltrace`, `eventLog`, `terminalOutput`,
## `scratchpad`, `traceLog`, `flow`, `pointList`, `fileTree`,
## `requestPanel` (Shared-DOM-Front-Ends Q8: the Request Panel role, its
## window loaded by the host's primary from the size this webview reports)
## and `lowLevelCode` (the Low Level Code panel: the stop's machine code, or
## a Nim recording's generated C, as the host lists it).

when not defined(js):
  {.error: "entries/vscode_panel runs in a VS Code webview (JS).".}

import std/options

import isonim/core/owner
import isonim/web/web_renderer
from isonim/web/dom_api import nil

import ../viewmodel/session_vm
from ../viewmodel/store/types import ScratchpadValueEntry, ScratchpadMoment
from ../viewmodel/viewmodels/scratchpad_vm import addValue, rememberMoment
from ../viewmodel/viewmodels/low_level_code_vm import LowLevelCodeVM
import ../viewmodel/viewport
import ../viewmodel/sync/[mirror_session, webview_transport]
import ../viewmodel/views/[isonim_state_view, isonim_calltrace_view,
                           isonim_event_log_view, isonim_terminal_output_view,
                           isonim_scratchpad_view, isonim_trace_log_view,
                           isonim_flow_view, isonim_point_list_view,
                           isonim_filesystem_view, isonim_request_panel_view,
                           isonim_low_level_code_view]
import ../viewmodel/views/pane_measure_dom
import ../viewmodel/viewmodels/origin_chain_vm
import isonim/core/[signals, computation]
import std/dom as dom
from ../ui/isonim_origin_chain import OriginChainPanel, newOriginChainPanel,
                                     renderPanelDom
import ../viewmodel/input/dom_pane_presses
import std/dom as stdlib_dom
from ../viewmodel/views/event_log_filter_dropdown_setup import setupFilterDropdown

const PanelKinds* = ["state", "calltrace", "eventLog", "terminalOutput",
                     "scratchpad", "traceLog", "flow", "pointList",
                     "fileTree", "requestPanel", "lowLevelCode"]
  ## The panels a webview can show, as its HTML names them.

proc panelKindOfPage(): cstring {.importjs:
  "((document.body && document.body.dataset.ctPanel) || '')".}
proc panelRootOfPage(): dom_api.Element {.importjs:
  "(document.getElementById('ct-panel-root') || document.body)".}
proc reportMounted(kind: cstring) {.importjs:
  "(function(k){ document.body.setAttribute('data-ct-mounted', k); })(#)".}

proc renderPanel(kind: string; s: SessionViewModel): dom_api.Element =
  ## The view of panel `kind` over the mirrored ViewModels; nil for a kind
  ## this module does not know.
  let r = WebRenderer()
  case kind
  of "state":
    renderStatePanel[WebRenderer, dom_api.Element](r, s.stateVM)
  of "calltrace":
    renderCalltracePanel[WebRenderer, dom_api.Element](r, s.calltraceVM)
  of "eventLog":
    renderEventLogPanel[WebRenderer, dom_api.Element](r, s.eventLogVM)
  of "terminalOutput":
    let panel = renderTerminalOutputPanel[WebRenderer, dom_api.Element](
      r, s.terminalOutputVM)
    decorateTerminalOutput(panel, s.terminalOutputVM)
    panel
  of "scratchpad":
    renderScratchpadPanel[WebRenderer, dom_api.Element](r, s.scratchpadVM)
  of "traceLog":
    renderTraceLogPanel[WebRenderer, dom_api.Element](r, s.traceLogVM)
  of "flow": renderFlowPanel[WebRenderer, dom_api.Element](r, s.flowVM)
  of "pointList":
    renderPointListPanel[WebRenderer, dom_api.Element](r, s.pointListVM)
  of "fileTree":
    renderFilesystemPanel[WebRenderer, dom_api.Element](r, s.fileTreeVM)
  of "requestPanel":
    renderRequestPanel[WebRenderer, dom_api.Element](r, s.requestPanelVM)
  of "lowLevelCode":
    renderLowLevelCodePanel[WebRenderer, dom_api.Element](r, s.lowLevelCodeVM)
  else: nil

proc mountOriginSidePanel(vm: OriginChainVM) =
  ## The Origin Chain side panel (Value-Origin §3.2.2) over the State
  ## panel, as the desktop draws it over its editor zone
  ## (`ui/state.renderOriginSidePanelDomReactive`): shown while the
  ## session's side panel is open and holds a chain. The chain is the
  ## host's (`vscode_host.showValueOrigin`), mirrored here; a hop clicked
  ## in it is sought by the host (`OriginChainVM.actionSink`).
  if vm.isNil:
    return
  let host = dom.document.createElement(cstring"aside")
  host.setAttribute(cstring"id", cstring"ct-origin-chain-side-panel")
  host.setAttribute(cstring"class", cstring"ct-origin-chain-side-panel")
  host.setAttribute(cstring"aria-label", cstring"Value origin chain panel")
  host.setAttribute(cstring"role", cstring"complementary")
  # The webview is the panel: the chain takes all of it, not the desktop's
  # strip at the window's edge.
  host.style.setProperty(cstring"top", cstring"0")
  host.style.setProperty(cstring"width", cstring"100%")
  host.style.setProperty(cstring"max-width", cstring"none")
  host.style.display = cstring"none"
  dom.document.body.appendChild(host)
  var panel = newOriginChainPanel()
  createEffect proc() =
    if vm.sidePanelShown():
      host.style.display = cstring"block"
      renderPanelDom(host, vm, panel)
    else:
      host.style.display = cstring"none"
      while not host.firstChild.isNil:
        host.removeChild(host.firstChild)

proc revealMarkedRow() {.importjs: """
  (function () {
    var row = document.querySelector('.low-level-code-instructions .active-instruction') ||
              document.querySelector('.low-level-code-instructions .execution-pointer');
    if (!row) { return; }
    var r = row.getBoundingClientRect();
    if (r.top < 0 || r.bottom > window.innerHeight) { row.scrollIntoView({ block: 'center' }); }
  })()""".}
proc afterFrame(f: proc()) {.importjs: "setTimeout(#, 0)".}

proc followMarkedRow(vm: LowLevelCodeVM) =
  ## The Low Level Code panel keeps the row the debugger's line marks (or
  ## the execution pointer) in view: a module's generated C runs to
  ## thousands of rows, and the marked one moves with every step.
  if vm.isNil:
    return
  createEffect proc() =
    discard vm.instructions.val
    discard vm.activeOffset.val
    discard vm.activeLine.val
    discard vm.store.debugger.val
    afterFrame(proc() = revealMarkedRow())

var activeMirror: MirrorSession
  ## This webview's mirror; one per page.

proc measuredPaneOf(kind: string): Option[MeasuredPane] =
  ## The measurement of panel `kind` (`views/pane_measure_dom`); none for a
  ## panel that loads no window by its viewport.
  case kind
  of "calltrace": some(mpCalltrace)
  of "state": some(mpState)
  of "traceLog": some(mpTraceLog)
  of "terminalOutput": some(mpTerminalOutput)
  of "eventLog": some(mpEventLog)
  of "requestPanel": some(mpRequestPanel)
  else: none(MeasuredPane)

proc mountVsCodePanel*(kind: string; root: dom_api.Element): MirrorSession =
  ## Mirror the host's session over this webview's channel and mount panel
  ## `kind` into `root`.
  let mirror = createMirrorSession(newWebviewSyncChannel(),
                                   relayActions = true, originChain = true)
  # The DOM reports a pane's size on every resize and scroll; the reports
  # are debounced on the browser's timer (Viewport-Driven-Loading V2,
  # Pattern 6) before they travel to the host.
  mirror.session.store.viewportScheduler = timeoutScheduler()
  # "Add value to scratchpad" from a call-trace argument: the mirror's
  # scratchpad forwards the value to the primary's.
  let scratchpad = mirror.session.scratchpadVM
  addToScratchpadHook = proc(name, text: string; moment: ScratchpadMoment) =
    scratchpad.addValue(ScratchpadValueEntry(expression: name,
                                             valueText: text, moment: moment))
  # Call Trace's "Remember Moment" (DM-AREQ4): the mirror's scratchpad
  # forwards the moment to the primary's.
  rememberMomentHook = proc(moment: ScratchpadMoment): bool =
    scratchpad.rememberMoment(moment)
  # A press on the panel's elements: the base keymap's pointer rows
  # (`pointer_rows`), performed on the mirror's ViewModels as the desktop
  # performs them (`dom_pane_presses`); the action relays to the primary.
  let session = mirror.session
  # The root is the panel's PANE scope element, as a desktop pane's host is,
  # so a press inside it names its pane (`paneKind`) to the pointer rows.
  let paneId = if kind == "requestPanel": "requests" else: kind
  dom_api.setAttribute(root, cstring"data-scope-kind", cstring"pane")
  dom_api.setAttribute(root, cstring"data-scope-id", cstring(paneId))
  installPanePointerRouting(proc(): SessionViewModel = session)
  createRoot proc(dispose: proc()) =
    let panel = renderPanel(kind, mirror.session)
    if not dom_api.isNodeNil(dom_api.Node(panel)):
      discard dom_api.appendChild(dom_api.Node(root), dom_api.Node(panel))
      # The panel reports what it shows — its rows, the first row, the depth
      # levels that fit — as the desktop's panel host does (HSF-V2). The
      # mirror relays each report to the host's primary, which asks the
      # replay for that window: the Call Trace's rows as it scrolls, the
      # Event Log's page (codetracer-vscode-extension#37, #40). The webview
      # lives as long as the panel, so the observer is never stopped.
      if kind == "state":
        mountOriginSidePanel(mirror.session.originChainVM)
      if kind == "eventLog" and not mirror.session.eventLogVM.isNil:
        setupFilterDropdown(cast[stdlib_dom.Element](panel), mirror.session.eventLogVM)
      if kind == "lowLevelCode":
        followMarkedRow(mirror.session.lowLevelCodeVM)
      let pane = measuredPaneOf(kind)
      if pane.isSome:
        discard startMeasuringPane(root, pane.get, mirror.session)
  mirror

when isMainModule:
  let kind = $panelKindOfPage()
  if kind in PanelKinds:
    activeMirror = mountVsCodePanel(kind, panelRootOfPage())
    reportMounted(cstring(kind))
