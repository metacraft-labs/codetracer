## ui/calltrace.nim — the Call Trace pane's component.
##
## On the desktop and the web page the pane is the session's `CalltraceVM`,
## rendered by its one generic view, which the panel host mounts into the
## container GoldenLayout creates (`ui/panel_host`). The store loads the
## sections the pane's viewport asks for and decodes the answers itself. What
## is left for this component is to be the target of the keys the renderer
## routes to the focused pane, and to hand each to the ViewModel's keyboard
## navigation (`calltrace_navigation`) — the same moves on every front-end.

import ui_imports, ../communication

import ./panel_host
import ./wasm_pane_split
import ../viewmodel/session_vm
import ../viewmodel/viewmodels/calltrace_navigation
from ../viewmodel/viewmodels/calltrace_vm import CalltraceVM
from ../viewmodel/views/isonim_calltrace_view import openCallSourceHook
from ../renderer import step
from ../../common/ct_event import CtReverseStepOut, DapStepBack
from ../viewmodel/store/types as call_site_types import StepDirection,
  sdReverseStepOut

# "Jump to Definition" on a call (D-117): the call's source in an editor tab,
# at the line its function starts, the debugger left where it is — the path
# every other "open this file" on the desktop takes (`ui/errors`).
openCallSourceHook = proc(path: string; line: int) =
  discard data.openLocation(cstring(path), line)

# "Jump to Call Site" steps with the toolbar's steps, which move the editor
# with them (D-117; `CalltraceVM.jumpToCallSite`): out of the call
# backwards, and one step back after a recorder's definition step.
desktopCallSiteStep = proc(direction: StepDirection) =
  data.step(if direction == sdReverseStepOut: CtReverseStepOut
            else: DapStepBack)

when defined(ctWasmPanes):
  proc ctwPanelsOwns(el: Element): bool
    {.importjs: "(globalThis.ctwPanels && globalThis.ctwPanels.owns ? globalThis.ctwPanels.owns(#) : false)".}
  proc ctwPanelsPress(op: cstring; el: Element): bool
    {.importjs: "(globalThis.ctwPanels ? globalThis.ctwPanels.press(#, #) : false)".}

proc focusInCallTrace(ev: Event): bool {.importjs:
  "((e) => !!(e.target && e.target.closest && e.target.closest('.calltrace-view')))(#)".}

# D-117 (review G8): focus that lands in the pane — a click on it, or Tab —
# makes it the component the arrow keys go to (`onUp` / `onDown` / `onLeft`
# / `onRight` below, through the client actions' `activeFocus`). Only
# `Alt+C` (`renderer.focusCalltrace`) did, so ↑ ↓ ← → did nothing after a
# click in the pane.
document.addEventListener(cstring"focusin", proc(ev: Event) =
  if not focusInCallTrace(ev):
    return
  let found = data.ui.componentMapping[Content.Calltrace]
  if found.len > 0 and not found[0].isNil:
    data.ui.activeFocus = found[0])

proc paneVM(): CalltraceVM =
  ## The ViewModel the pane renders: the shown session's.
  let session = panelSession()
  if session.isNil: nil else: session.calltraceVM

proc toggleSelectedCall*() =
  ## `list.toggle-expand` on the pane, for the key router, which cannot import
  ## this module. When the WASM core draws the calltrace, routes to the core via
  ## `ctwPanels.press("calltrace.toggle-call")` on the selected row.
  when defined(ctWasmPanes):
    if drawnByWasmCore(Content.Calltrace):
      let paneEl = document.querySelector(cstring"[data-scope-id='calltrace']")
      if not paneEl.isNil and ctwPanelsOwns(paneEl):
        let selectedRow = paneEl.querySelector(
          cstring".calltrace-call-line.event-selected")
        if not selectedRow.isNil:
          discard ctwPanelsPress(cstring"calltrace.toggle-call", selectedRow)
        return
  let vm = paneVM()
  if not vm.isNil:
    vm.toggleSelected()

method register*(self: CalltraceComponent, api: MediatorWithSubscribers) =
  ## No subscriptions: the pane's data is the session's store.
  self.api = api


method onUp*(self: CalltraceComponent) {.async.} =
  let vm = paneVM()
  if not vm.isNil: vm.moveSelection(-1)

method onDown*(self: CalltraceComponent) {.async.} =
  let vm = paneVM()
  if not vm.isNil: vm.moveSelection(1)

method onLeft*(self: CalltraceComponent) {.async.} =
  let vm = paneVM()
  if not vm.isNil: vm.selectParent()

method onRight*(self: CalltraceComponent) {.async.} =
  let vm = paneVM()
  if not vm.isNil: vm.selectFirstChild()

method onEnter*(self: CalltraceComponent) {.async.} =
  let vm = paneVM()
  if not vm.isNil: vm.activateSelected()

method onPageUp*(self: CalltraceComponent) {.async.} =
  let vm = paneVM()
  if not vm.isNil: vm.pageSelection(-1)

method onPageDown*(self: CalltraceComponent) {.async.} =
  let vm = paneVM()
  if not vm.isNil: vm.pageSelection(1)

method onGotoStart*(self: CalltraceComponent) {.async.} =
  let vm = paneVM()
  if not vm.isNil: vm.selectFirst()

method onGotoEnd*(self: CalltraceComponent) {.async.} =
  let vm = paneVM()
  if not vm.isNil: vm.selectLast()

method onFocus*(self: CalltraceComponent) {.async.} =
  ## Focusing the pane selects the first visible call when nothing is
  ## selected, so the arrow keys have somewhere to start.
  let vm = paneVM()
  if not vm.isNil: vm.moveSelection(0)

method onFindOrFilter*(self: CalltraceComponent) {.async.} =
  ## The pane's search box takes the focus.
  let forms = document.getElementsByClass(
    cstring("calltrace-search-form-" & $self.id))
  if forms.len() > 0:
    let inputs = forms[0].Element.getElementsByTagName(cstring"input")
    if inputs.len() > 0:
      inputs[0].focus()
