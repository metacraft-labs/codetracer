## ui/panel_host.nim — whoever creates a panel's container mounts the panel.
##
## Shared-DOM-Front-Ends D4. A pane's view never looks for its container:
## GoldenLayout's component factory (`ui/layout.nim`) — the one place that
## knows the container exists, because it has just created it — calls
## `mountPanel` on it, synchronously, and disposes the mount when GoldenLayout
## destroys the container. There is no timer, no polling for an element id and
## no "is it still mounted" latch.
##
## The panel's ViewModel is the session's (`initializePanelViewModels`); the
## view is the pane's one generic proc, rendered under `WebRenderer` inside a
## reactive root this module owns. A container created before the session
## exists — GoldenLayout builds the layout before the renderer has a trace —
## is held and mounted the moment the session is installed.
##
## WHICH SESSION: the one of the TAB WHOSE CONTAINER HOLDS THE HOST. Every tab
## of a desktop window is an independent session with its own ViewModels
## (`GUI/Multi-Window-Tab-Management.md` §Tab Behavior rules 1 and 2;
## `ui/session_viewmodels.nim`), and every tab's DOM lives in one document, so
## one window-global session would draw one tab's data into every tab's panes
## — which is what it did while the window had one `SessionViewModel`. The
## host process installs the rule (`setPanelSessionResolver`); a host outside
## every tab container (the auto-hide overlay) shows the tab on screen, and is
## re-rendered when another tab is shown (`refreshPanelSessions`).
##
## The panes reached this way are `PanelHostKinds`; the others still mount
## through `ui/layout.mountPaneForState` until their views are converted.

import std/[options, sequtils, json, jsffi]

import isonim/core/[owner, signals, computation, batch]
import isonim/web/web_renderer
from isonim/web/dom_api import nil
from ./pane_host_lookup import findPaneHost
import ./wasm_pane_split

import ../types
from ../communication import emit
from ../../common/ct_event import InternalAddToScratchpad
import ../viewmodel/session_vm
import ../viewmodel/viewmodels/repl_vm
from ../viewmodel/viewmodels/calltrace_vm import followDebuggerCall
from ../viewmodel/store/types as call_site_types import StepDirection
from ../viewmodel/viewmodels/state_vm import StateVM
from ../viewmodel/viewmodels/low_level_code_vm import setShown
from ../viewmodel/store/replay_data_store import nil
from ../viewmodel/store/types as vm_types import nil
import ../viewmodel/views/[isonim_calltrace_view, isonim_state_view,
                            isonim_low_level_code_view,
                            isonim_point_list_view, isonim_step_list_view,
                            isonim_build_view,
                            isonim_errors_view, isonim_scratchpad_view,
                            isonim_repl_view, isonim_filesystem_view,
                            isonim_command_palette_view]
import ../viewmodel/views/[isonim_search_results_view, isonim_trace_log_view,
                            isonim_terminal_output_view, isonim_event_log_view,
                            isonim_sequence_diagram_view, isonim_extensions_page_view]
from ../viewmodel/viewmodels/sequence_diagram_vm import followDebuggerMoves,
  fetchWindow, SequenceDefaultWindowCount
from ../viewmodel/viewmodels/event_log_vm import followStop, EventLogVM,
  columnsToJson, columnsFromJson
import ../viewmodel/views/pane_measure_dom
from ../viewmodel/viewport import Viewport

const
  PanelHostKinds* = {Content.Calltrace, Content.State, Content.LowLevelCode,
                     Content.PixelHistory, Content.CellHistory, Content.ShaderDebug,
                     Content.VideoPlayer, Content.PointList,
                     Content.StepList,
                     Content.Build, Content.BuildErrors,
                     Content.SearchResults, Content.TraceLog,
                     Content.TerminalOutput, Content.AgentWorkspace,
                     Content.RequestPanel, Content.AgentActivity,
                     Content.Scratchpad, Content.Repl, Content.Filesystem,
                     Content.TestResults, Content.Constraints,
                     Content.CI, Content.CiLog,
                     Content.CommandPalette, Content.Verification,
                     Content.UnifiedDiff, Content.VCS, Content.EventLog,
                     Content.SequenceDiagram, Content.ExtensionsPage, Content.Shell,
                     Content.ValueOrigin}
    ## The panes `mountPanel` renders.

type
  PanelRenderer* = proc(r: WebRenderer; host: dom_api.Element;
                        session: SessionViewModel): dom_api.Element
    ## Renders a pane whose ViewModel its own module owns, inside the mount's
    ## reactive root; `host` is the container (its id names the component of
    ## a pane that has several).

  PanelDecorator* = proc(host: dom_api.Element; session: SessionViewModel)
    ## Browser behaviour a pane's host adds around its view — run inside the
    ## mount's reactive root, so the effects it creates are disposed with it.

  PanelMount* = ref object
    ## One mounted pane: its host, what it shows, and the root to dispose.
    host: dom_api.Element
    kind: Content
    session: SessionViewModel
      ## The session it was rendered over; nil while it waits for one.
    disposeRoot: proc()
    stopMeasuring: StopMeasuring
    disposed: bool

var decorators: array[Content, PanelDecorator]
var renderers: array[Content, PanelRenderer]
  ## Per pane whose ViewModel the session does not own (the visual-replay
  ## and agent panes): the module that owns it registers how to render it
  ## (`setPanelRenderer`).
  ## Per pane, set by the module that owns the pane's host behaviour.
const WindowChromeKinds = {Content.CommandPalette}
  ## Panes of the window's own chrome (the caption bar's command prompt):
  ## drawn whichever tab is shown, never left empty.

var chromeSession: SessionViewModel
  ## The session the window's chrome last rendered over.

var shownSession: SessionViewModel
  ## The session of the tab on screen; nil until the renderer has one. What
  ## a host shows when no resolver is installed (a single-session page), and
  ## what the panes' key handlers act on (`panelSession`).
var resolveSession: proc(host: dom_api.Element): SessionViewModel
  ## Which session a host's pane shows (`setPanelSessionResolver`).
var desktopCallSiteStep*: proc(direction: StepDirection)
  ## The desktop's toolbar steps (`ui/calltrace` installs them): what a Call
  ## Trace's "Jump to Call Site" steps with (`CalltraceVM.hostStep`, D-117).
  ## Nil on a host without them.
var waiting: seq[PanelMount]
  ## Mounts whose container exists but whose session did not yet.
var live: seq[PanelMount]
  ## Every mount not yet disposed, so a destroyed container can dispose the
  ## ones inside it — and only those: a pane auto-hide pins or unpins moves
  ## its DOM to a new container before GoldenLayout destroys the old one.

proc containsNode(outer, inner: dom_api.Element): bool
  {.importjs: "#.contains(#)".}

# ---------------------------------------------------------------------------
# HSF-V2: THE HOST REPORTS WHAT EACH PANE SHOWS
# ---------------------------------------------------------------------------
#
# The measurement is `views/pane_measure_dom`, shared with the VS Code panel
# webviews (`entries/vscode_panel`). The views measure nothing for their
# ViewModels.

proc measuredPaneOf(kind: Content): Option[MeasuredPane] =
  ## The measurement of a pane the host mounts; none for a pane the host does
  ## not measure.
  case kind
  of Content.Calltrace: some(mpCalltrace)
  of Content.State: some(mpState)
  of Content.TraceLog: some(mpTraceLog)
  of Content.TerminalOutput: some(mpTerminalOutput)
  of Content.EventLog: some(mpEventLog)
  of Content.RequestPanel: some(mpRequestPanel)
  else: none(MeasuredPane)

when defined(ctWasmPanes):
  proc ctwMeasured(host: dom_api.Element; pane: cstring; rows, cols, firstRow: int;
                   rowPx: float) {.importjs: "globalThis.ctwPanels.measured(#, #, #, #, #, #)".}
  proc ctwEventLogExtent(host: dom_api.Element): JsObject
    {.importjs: "globalThis.ctwPanels.eventLogExtent(#)".}
  proc paneClientHeight(el: dom_api.Element): float {.importjs: "(#.clientHeight || 0)".}
  proc devicePixelScale(): float {.importjs: "(window.devicePixelRatio || 1)".}
  proc setScrollExtent(el: dom_api.Element; pixels: float)
    {.importjs: "#.parentElement.style.setProperty('--ct-event-log-scroll-height', # + 'px')".}

proc startMeasuring(m: PanelMount; session: SessionViewModel) =
  ## Attach the pane's one observer and one scroll listener
  ## (`startMeasuringPane`).
  let pane = measuredPaneOf(m.kind)
  if pane.isNone:
    return
  when defined(ctWasmPanes):
    if drawnByWasmCore(m.kind):
      # The WebAssembly core's pane, measured here as the shell measures its
      # own and reported to the core (`ctwPanels.measured`); the event log's
      # scroll extent from the core's length and pitch.
      let host = m.host
      let name = cstring(wasmPaneName(m.kind))
      let project =
        if m.kind == Content.EventLog:
          proc(scroller: dom_api.Element) =
            let e = ctwEventLogExtent(host)
            let content = e[0].to(float) * e[1].to(float)
            scroller.setScrollExtent(physicalScrollExtent(
              content, scroller.paneClientHeight, devicePixelScale()))
        else: nil
      m.stopMeasuring = startMeasuringPaneFor(host, pane.get, session,
        proc(v: Viewport; rowPx: float) =
          ctwMeasured(host, name, v.rows, v.cols, v.firstRow, rowPx),
        project)
      return
  m.stopMeasuring = startMeasuringPane(m.host, pane.get, session)

proc unrender(m: PanelMount) =
  ## Stop `m`'s measuring and dispose its reactive root, keeping the mount.
  if not m.stopMeasuring.isNil:
    m.stopMeasuring()
    m.stopMeasuring = nil
  if not m.disposeRoot.isNil:
    m.disposeRoot()
    m.disposeRoot = nil

when defined(ctWasmPanes):
  proc ctwShellMirror(session: SessionViewModel; json: cstring)
      {.importjs: "globalThis.ctwPanels.shellMirror(#, #)".}

  proc notifyProcessSwitched*(session: SessionViewModel) =
    ## Tell the WebAssembly pane core that the tab's active process rotated so
    ## it drops stale Variables / Calltrace rows, resets StopLoader keys, and
    ## reloads the Event Log for the newly selected process immediately.
    if not session.isNil:
      ctwShellMirror(session, cstring($(%*{"resetProcess": true})))
else:
  proc notifyProcessSwitched*(session: SessionViewModel) =
    discard

when defined(ctWasmPanes):

  proc mirrorEventLog(session: SessionViewModel) =
    ## The tab's EventLogVM is the one the shell's Event Log integrations act
    ## on (`ui/event_log`: the filter drop-down, the header grips and the
    ## widths remembered across sessions, the Columns menu's drag, the
    ## reload after a tracepoint run); its filter, columns and reloads are
    ## mirrored into the core that draws the pane. Inside the mount's root,
    ## so they stop with it.
    let vm = session.eventLogVM
    if vm.isNil:
      return
    createEffect proc() =
      let kinds = vm.selectedKinds.val
      ctwShellMirror(session, cstring($(%*{"kinds": kinds})))
    createEffect proc() =
      let columns = vm.columns.val
      ctwShellMirror(session, cstring($(%*{"columns": columnsToJson(columns)})))
    var first = true
    createEffect proc() =
      discard vm.reloadToken.val
      if first:
        first = false
        return
      ctwShellMirror(session, cstring($(%*{"reload": true})))

  proc mirrorProcessList(session: SessionViewModel) =
    ## Mirror `session.processTree.entries` and `session.activeProcessRecordingId`
    ## into the WebAssembly core so its Call Trace panel header Process Picker
    ## stays in sync with the page's multi-process session state.
    if session.isNil or session.processTree.isNil:
      return
    createEffect proc() =
      let entries = session.processTree.entries.val
      let activeId = session.activeProcessRecordingId.val
      var arr = newJArray()
      for e in entries:
        arr.add(%*{
          "recordingId": e.recordingId,
          "role": e.role,
          "displayName": e.displayName,
          "threadCount": int(e.threadCount),
        })
      ctwShellMirror(session, cstring($(%*{
        "processes": arr,
        "activeProcessRecordingId": activeId,
      })))

  proc mirrorRepl(session: SessionViewModel) =
    ## The REPL's state is the page's (`ui/repl.syncReplConfigIntoVM`):
    ## whether the configuration turns it on (`config.repl`), whether the
    ## recording's kind has one at all (`materialized`, with the language its
    ## message names), and the history the page's debugger answers fill. The
    ## core that draws the pane builds its own ReplVM and was never told any
    ## of it, so on every trace it said "The REPL is turned off in the current
    ## configuration" (found on Linux, 2026-12-27). Each change is mirrored;
    ## a line typed in the core's pane comes back as `replRun` (`shellAction`).
    let vm = session.replVM
    createEffect proc() =
      var history = newJArray()
      for entry in vm.history.val:
        history.add(%*{"input": entry.input, "kind": ord(entry.output.kind),
                       "output": entry.output.output})
      ctwShellMirror(session, cstring($(%*{"repl": {
        "enabled": vm.replEnabled.val,
        "materialized": vm.materialized.val,
        "langName": vm.langName.val,
        "history": history,
      }})))

  proc ctwMount(pane: cstring; host: dom_api.Element; session: SessionViewModel)
      {.importjs: "globalThis.ctwPanels.mount(#, #, #)".}
    ## `-d:ctWasmPanes`: the engine-fed panes this host mounts
    ## (`wasm_pane_split.WasmCorePaneKinds`) are the WebAssembly core's
    ## (`web_core/web_core_panels.js`), placed here — the core of the tab
    ## `session` is, over that tab's own connection to the engine.

proc render(m: PanelMount; session: SessionViewModel) =
  ## Render `m`'s pane into its host over `session`, in a root of its own,
  ## replacing whatever it rendered before.
  m.unrender()
  m.session = session
  if m.kind in WindowChromeKinds and not session.isNil:
    chromeSession = session
  let host = m.host
  let node = dom_api.Node(host)
  while not dom_api.isNodeNil(node.firstChild):
    discard dom_api.removeChild(node, node.firstChild)
  let mount = m
  createRoot proc(dispose: proc()) =
    mount.disposeRoot = dispose
    let r = WebRenderer()
    when defined(ctWasmPanes):
      let byCore = drawnByWasmCore(mount.kind)
    else:
      const byCore = false
    if byCore:
      when defined(ctWasmPanes):
        # The WebAssembly core draws the engine-fed panes
        # (`web_core/web_core_panels.js`), over this tab's own connection to
        # the engine; the shell draws the panes it feeds
        # (`ui/wasm_pane_split.nim`).
        ctwMount(cstring(wasmPaneName(mount.kind)), host, session)
        if mount.kind == Content.Calltrace and not session.isNil:
          mirrorProcessList(session)
        if mount.kind == Content.EventLog and not session.isNil:
          mirrorEventLog(session)
        if mount.kind == Content.Repl and not session.isNil and
            not session.replVM.isNil:
          mirrorRepl(session)
        if mount.kind == Content.State and not session.isNil and
            not session.store.isNil:
          # The code line above the variables is the page's editor's
          # (`ui/editor.syncCodeStateLine`), written into the tab's store.
          let store = session.store
          createEffect proc() =
            let line = store.locals.codeStateLine.val
            ctwShellMirror(session, cstring($(%*{"codeStateLine": line})))
    else:
      case mount.kind
      of Content.Calltrace:
        let panel = renderCalltracePanel[WebRenderer, dom_api.Element](
          r, session.calltraceVM)
        dom_api.appendChild(node, dom_api.Node(panel))
      of Content.State:
        # Track `session.activeStateVM()` reactively using `createDetachedRoot`
        # so multi-process switches rebind the State panel cleanly without
        # disposing the rendered panel on `activeProcessRecordingId` updates.
        var activeSubDispose: proc() = nil
        var activeVm: StateVM = nil
        onCleanup proc() =
          if not activeSubDispose.isNil:
            let d = activeSubDispose
            activeSubDispose = nil
            d()
        createEffect proc() =
          let vm = session.activeStateVM()
          if vm.isNil or vm == activeVm:
            return
          activeVm = vm
          if not activeSubDispose.isNil:
            let prev = activeSubDispose
            activeSubDispose = nil
            prev()
          while not dom_api.isNodeNil(node.firstChild):
            discard dom_api.removeChild(node, node.firstChild)
          untrack proc() =
            createDetachedRoot proc(subDispose: proc()) =
              activeSubDispose = subDispose
              let panel = renderStatePanel[WebRenderer, dom_api.Element](r, vm)
              dom_api.appendChild(node, dom_api.Node(panel))
              let decorate = decorators[Content.State]
              if not decorate.isNil:
                decorate(host, session)
      of Content.LowLevelCode:
        let panel = renderLowLevelCodePanel[WebRenderer, dom_api.Element](
          r, session.lowLevelCodeVM)
        dom_api.appendChild(node, dom_api.Node(panel))
      of Content.PointList:
        let panel = renderPointListPanel[WebRenderer, dom_api.Element](
          r, session.pointListVM)
        dom_api.appendChild(node, dom_api.Node(panel))
      of Content.StepList:
        let panel = renderStepListPanel[WebRenderer, dom_api.Element](
          r, session.stepListVM)
        dom_api.appendChild(node, dom_api.Node(panel))
      of Content.Build:
        let panel = renderBuildPanel[WebRenderer, dom_api.Element](
          r, session.buildVM)
        dom_api.appendChild(node, dom_api.Node(panel))
      of Content.BuildErrors:
        let panel = renderErrorsPanel[WebRenderer, dom_api.Element](
          r, session.errorsVM)
        dom_api.appendChild(node, dom_api.Node(panel))
      of Content.SearchResults:
        let panel = renderSearchResultsPanel[WebRenderer, dom_api.Element](
          r, session.searchResultsVM)
        dom_api.appendChild(node, dom_api.Node(panel))
      of Content.TraceLog:
        let panel = renderTraceLogPanel[WebRenderer, dom_api.Element](
          r, session.traceLogVM)
        dom_api.appendChild(node, dom_api.Node(panel))
      of Content.TerminalOutput:
        let panel = renderTerminalOutputPanel[WebRenderer, dom_api.Element](
          r, session.terminalOutputVM)
        dom_api.appendChild(node, dom_api.Node(panel))
        decorateTerminalOutput(panel, session.terminalOutputVM)
      of Content.EventLog:
        let panel = renderEventLogPanel[WebRenderer, dom_api.Element](
          r, session.eventLogVM)
        dom_api.appendChild(node, dom_api.Node(panel))
      of Content.SequenceDiagram:
        if not session.sequenceDiagramVM.isNil:
          let vm = session.sequenceDiagramVM
          if vm.onSwitchProcessProc.isNil:
            let s = session
            vm.onSwitchProcessProc = proc(recordingId: string) =
              s.onSwitchProcess(recordingId, runToEntry = false)
          vm.followDebuggerMoves(session.activeProcessRecordingId)
          vm.fetchWindow(0, SequenceDefaultWindowCount,
                         anchorToCurrentStep = vm.followPlayhead.val)
          let panel = renderSequenceDiagramPanel[WebRenderer, dom_api.Element](
            r, vm)
          dom_api.appendChild(node, dom_api.Node(panel))
      of Content.Scratchpad:
        let panel = renderScratchpadPanel[WebRenderer, dom_api.Element](
          r, session.scratchpadVM)
        dom_api.appendChild(node, dom_api.Node(panel))
      of Content.Repl:
        let panel = renderReplPanel[WebRenderer, dom_api.Element](
          r, session.replVM)
        dom_api.appendChild(node, dom_api.Node(panel))
      of Content.Filesystem:
        let panel = renderFilesystemPanel[WebRenderer, dom_api.Element](
          r, session.fileTreeVM)
        dom_api.appendChild(node, dom_api.Node(panel))
      of Content.CommandPalette:
        let panel = renderCommandPalettePanel[WebRenderer, dom_api.Element](
          r, session.commandPaletteVM)
        dom_api.appendChild(node, dom_api.Node(panel))
      of Content.ExtensionsPage:
        if not session.extensionsPageVM.isNil:
          let panel = renderExtensionsPage[WebRenderer, dom_api.Element](
            r, session.extensionsPageVM)
          dom_api.appendChild(node, dom_api.Node(panel))
      else:
        let renderPane = renderers[mount.kind]
        if not renderPane.isNil:
          dom_api.appendChild(node, dom_api.Node(renderPane(r, host, session)))
    let decorate = decorators[mount.kind]
    if not decorate.isNil and not (not byCore and mount.kind == Content.State):
      decorate(host, session)
    mount.startMeasuring(session)

proc reportShown(session: SessionViewModel) =
  ## Tell the session's ViewModels which of the panes that load only while
  ## shown are mounted: the stop loader asks for the low-level code only
  ## then, and Sync Scroll enables cleanly when both Event Log and Sequence
  ## Diagram panes are open. Only `session`'s own mounts count.
  if session.isNil:
    return
  if not session.lowLevelCodeVM.isNil:
    session.lowLevelCodeVM.setShown(
      live.anyIt(it.kind == Content.LowLevelCode and it.session == session and
                 not it.disposeRoot.isNil))
  let bothTimelinePanesOpen =
    live.anyIt(it.kind == Content.EventLog and it.session == session and not it.disposeRoot.isNil) and
    live.anyIt(it.kind == Content.SequenceDiagram and it.session == session and not it.disposeRoot.isNil)
  if not session.eventLogVM.isNil and not session.eventLogVM.syncScrollAvailable.isNil:
    session.eventLogVM.syncScrollAvailable.val = bothTimelinePanesOpen
  if not session.sequenceDiagramVM.isNil and not session.sequenceDiagramVM.syncScrollAvailable.isNil:
    session.sequenceDiagramVM.syncScrollAvailable.val = bothTimelinePanesOpen

proc sessionFor(host: dom_api.Element): SessionViewModel =
  ## The session `host`'s pane shows: the resolver's answer, or the shown
  ## session where no resolver is installed.
  if resolveSession.isNil: shownSession else: resolveSession(host)

proc sessionForMount(host: dom_api.Element; kind: Content): SessionViewModel =
  ## The session `kind`'s pane in `host` shows. A pane of the window's chrome
  ## keeps the session it last showed while the tab on screen has none (a
  ## "+" tab's welcome screen): the caption bar's command prompt stays drawn
  ## there — faded and inert, `welcome_screen.styl` — instead of an empty
  ## gap where the chrome was rebuilt.
  result = sessionFor(host)
  if result.isNil and kind in WindowChromeKinds:
    result = chromeSession

proc prepare(session: SessionViewModel) =
  ## What a session's panes need from the host once, before the first of
  ## them renders. Idempotent: both only set a mode on the ViewModel.
  if session.isNil:
    return
  # The desktop and the web mark the call the debugger is in after every
  # move, as the Call Trace component did before it was mounted here.
  #
  # A pane the WebAssembly core draws follows the debugger in the core
  # (`web_core.mountPanes`): the tab's own ViewModel following it as well
  # would ask the engine for every move's call-trace section and event a
  # second time, for a pane nobody sees, and the engine answers one request
  # at a time — the editor's flow waited behind them.
  when defined(ctWasmPanes):
    let calltraceHere = not drawnByWasmCore(Content.Calltrace)
    let eventLogHere = not drawnByWasmCore(Content.EventLog)
  else:
    const calltraceHere = true
    const eventLogHere = true
  if calltraceHere and not session.calltraceVM.isNil:
    session.calltraceVM.followDebuggerCall()
    # "Jump to Call Site" steps out with the toolbar's own step, the one
    # that moves the desktop's editor (D-117).
    if not desktopCallSiteStep.isNil:
      session.calltraceVM.hostStep = desktopCallSiteStep
  # The Event Log marks the current event, and asks for it after a move, as
  # the terminal's and GPUI's do (HSF-D6).
  if eventLogHere and not session.eventLogVM.isNil:
    session.eventLogVM.followStop()

proc panelHostComponentId*(host: dom_api.Element): int {.importjs:
  "(function(e){var p=(e.id||'').split('-');var n=Number(p[p.length-1]);return isNaN(n)?0:n;})(#)".}
  ## The `<id>` of a host whose id is `<pane>Component-<id>`: which of the
  ## pane's components a `PanelRenderer` renders, for a pane that has several.

proc setPanelRenderer*(kind: Content; render: PanelRenderer) =
  ## Install how `kind` renders, for a pane whose ViewModel the session does
  ## not own. `kind` must be in `PanelHostKinds`.
  renderers[kind] = render

proc setPanelDecorator*(kind: Content; decorate: PanelDecorator) =
  ## Install the host behaviour for `kind`'s mounts made from now on.
  decorators[kind] = decorate

proc mountPanel*(host: dom_api.Element; kind: Content): PanelMount =
  ## Mount the pane `kind` into `host`, now if the session exists, else as
  ## soon as it does (`setPanelSession`). `kind` must be in `PanelHostKinds`.
  doAssert kind in PanelHostKinds, $kind & " is not mounted by the panel host"
  result = PanelMount(host: host, kind: kind)
  live.add result
  let session = sessionForMount(host, kind)
  if session.isNil:
    waiting.add result
  else:
    session.prepare()
    result.render(session)
    reportShown(session)

proc dispose*(m: PanelMount) =
  ## Dispose the pane's reactive root; its container is GoldenLayout's.
  if m.isNil or m.disposed:
    return
  m.disposed = true
  waiting.keepItIf(it != m)
  live.keepItIf(it != m)
  let session = m.session
  m.unrender()
  m.session = nil
  reportShown(session)

proc refreshPanelSessions*() =
  ## Ask every live mount again which session it shows, and act on the
  ## answer: a mount waiting for a session that now exists is rendered, and a
  ## mount whose host now shows a different session than it rendered — the
  ## auto-hide overlay after a tab switch, a tab's host rendered before that
  ## tab had ViewModels of its own — is rendered again over it. A mount whose
  ## session is unchanged is left alone, so a tab switch does not rebuild the
  ## panes of the tabs it shows and hides.
  ##
  ## Called by the host whenever the answer can have changed: a session got
  ## its ViewModels, the shown tab changed, a tab was closed.
  var touched: seq[SessionViewModel] = @[]
  for m in live:
    if m.disposed:
      continue
    let session = sessionForMount(m.host, m.kind)
    if session.isNil or session == m.session:
      continue
    if not m.session.isNil and m.session notin touched:
      touched.add m.session
    session.prepare()
    m.render(session)
    if session notin touched:
      touched.add session
  waiting = live.filterIt(not it.disposed and it.session.isNil)
  for session in touched:
    reportShown(session)

proc setPanelSessionResolver*(
    resolve: proc(host: dom_api.Element): SessionViewModel) =
  ## Install which session a host's pane shows — on the desktop, the session
  ## of the tab whose container holds it (`ui_js`). Nil restores the default:
  ## every host shows the session `setPanelSession` installed.
  resolveSession = resolve
  refreshPanelSessions()

# "Add value to scratchpad" on a call-trace argument: the desktop's scratchpad
# takes values over the tab's event bus (`ui/scratchpad`'s
# `InternalAddToScratchpad` subscription). The view only calls the hook, so it
# can be rendered outside the desktop (`codetracer_ui_components`).
proc rawScratchpadValue(text: string): Value =
  Value(kind: TypeKind.Raw, typ: RAW_TYPE, r: cstring(text), isLiteral: false)

addToScratchpadHook = proc(name, text: string) =
  if data.sessions.len == 0:
    return
  data.sessions[data.activeSessionIndex].viewsApi.emit(
    InternalAddToScratchpad,
    ValueWithExpression(expression: cstring(name),
                        value: rawScratchpadValue(text)))

when defined(ctWasmPanes):
  proc writeShellClipboard(text: cstring)
    {.importjs: "(navigator.clipboard ? navigator.clipboard.writeText(#).catch(function(){}) : null)".}

  proc shellAction(json: cstring; sessionObj: JsObject) =
    ## What a tab's WebAssembly core asks of the page
    ## (`web_core/web_core_panels.js`'s `onAction`): the parts of a pane's
    ## feature the shell draws.
    ##   `showOrigin` — the value-origin side panel, opened through that
    ##     tab's StateVM bridge (`ui/state.createSessionOriginChainVM`);
    ##   `scratchpad` — a value for the Scratchpad, as the shell's own panes
    ##     send one (`addToScratchpadHook`);
    ##   `eventLogColumns` — the columns the core's Event Log pane changed;
    ##   `replRun` — a line typed in the REPL pane, for the page's debugger;
    ##   `switchProcess` — a recording to make the tab's active one, from a
    ##     marker chip whose counterpart is there (`EventLogVM.jumpToCounterpart`),
    ##     as a click in the process tree does.
    ##   `recordingEnd` — where the recording ends, as the core's store
    ##     learned it from the Event Log it loads (D-131): the page's store
    ##     takes it, so the shell's Trace Log measures its tick bars as the
    ##     Event Log does.
    let j = try: parseJson($json) except CatchableError: newJObject()
    let session =
      if sessionObj.isNil or sessionObj.isUndefined: shownSession
      else: cast[SessionViewModel](sessionObj)
    if j.hasKey("showOrigin") and not session.isNil and
        not session.stateVM.isNil and
        not session.stateVM.onShowOriginProc.isNil:
      let o = j["showOrigin"]
      session.stateVM.onShowOriginProc(o{"expression"}.getStr,
        vm_types.Location(file: o{"file"}.getStr, line: o{"line"}.getInt,
                          column: o{"column"}.getInt))
    if j.hasKey("recordingEnd") and not session.isNil and
        not session.store.isNil:
      let ending = j["recordingEnd"].getBiggestInt(0)
      if ending > 0:
        replay_data_store.raiseRecordingEnd(session.store, uint64(ending))
    if j.hasKey("switchProcess") and not session.isNil:
      let runToEntry = not j{"skipRunToEntry"}.getBool(false)
      session.onSwitchProcess(j["switchProcess"].getStr, runToEntry = runToEntry)
    if j.hasKey("replRun") and not session.isNil and
        not session.replVM.isNil:
      # A line typed in the core's REPL pane: the page's ReplVM sends it to
      # the debugger and keeps the history, which `mirrorRepl` hands back.
      session.replVM.submitInput(j["replRun"].getStr)
    if j.hasKey("scratchpad"):
      let v = j["scratchpad"]
      addToScratchpadHook(v{"name"}.getStr, v{"text"}.getStr)
    # A call's menu (D-117, `web_core.callMenuRun`): its arguments for the
    # Scratchpad, its name for the clipboard, its source for an editor tab.
    for v in j{"scratchpadValues"}.getElems:
      addToScratchpadHook(v{"name"}.getStr, v{"text"}.getStr)
    if j.hasKey("copy"):
      writeShellClipboard(cstring(j["copy"].getStr))
    if j.hasKey("openSource") and not openCallSourceHook.isNil:
      let src = j["openSource"]
      openCallSourceHook(src{"path"}.getStr, src{"line"}.getInt)
    if j.hasKey("eventLogColumns") and not session.isNil and
        not session.eventLogVM.isNil:
      # The core's pane changed its columns (a column shown or hidden from
      # its menu): the tab's EventLogVM takes them, so the shell's grips and
      # remembered widths start from them.
      let vm = session.eventLogVM
      let columns = columnsFromJson(j["eventLogColumns"], vm.columns.val)
      if columns != vm.columns.val:
        vm.columns.val = columns

  proc installShellAction(f: proc(json: cstring; sessionObj: JsObject))
      {.importjs: "globalThis.ctwShellAction = #".}
  installShellAction(shellAction)

proc setPanelSession*(session: SessionViewModel) =
  ## Install the session of the tab on screen, and mount or re-render every
  ## pane whose session that changes (`refreshPanelSessions`).
  shownSession = session
  refreshPanelSessions()

proc ensurePanelMounted*(host: dom_api.Element; kind: Content) =
  ## Mount `kind` into `host` unless a live mount already renders there — for
  ## a container rebuilt outside GoldenLayout (an auto-hide panel restored
  ## from its saved state), which reaches `mountPaneForState` rather than the
  ## factory.
  for m in live:
    if m.host == host:
      return
  discard mountPanel(host, kind)

proc disposePanelsIn*(container: dom_api.Element) =
  ## GoldenLayout destroyed `container`: dispose the panes still inside it.
  let inside = live.filterIt(containsNode(container, it.host))
  for m in inside:
    m.dispose()

proc panelSession*(): SessionViewModel =
  ## The session of the tab on screen, or nil before the renderer has one —
  ## for a pane's key handlers, which act on the same ViewModel the focused
  ## (and therefore shown) pane renders.
  shownSession

proc ensurePanelMountedById*(containerId: cstring; kind: Content;
                             activeTab: int) =
  ## `ensurePanelMounted` on tab `activeTab`'s host with id `containerId`, if
  ## that tab has one. Every tab of a window carries the same pane ids, so a
  ## document-wide lookup would find the first tab's host
  ## (`pane_host_lookup.findPaneHost`).
  let host = findPaneHost(containerId, activeTab)
  if not dom_api.isNodeNil(dom_api.Node(host)):
    ensurePanelMounted(host, kind)
