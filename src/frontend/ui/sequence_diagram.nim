## ui/sequence_diagram.nim
##
## Native pane bridge for CodeTracer's strictly backend-windowed multi-process
## Sequence Diagram (`Content.SequenceDiagram`).
##
## The view itself lives in `viewmodel/views/isonim_sequence_diagram_view.nim`
## and the strictly windowed ViewModel lives in
## `viewmodel/viewmodels/sequence_diagram_vm.nim`. This module provides:
## - `SequenceDiagramComponent` keyboard / restart / registration hooks
## - `mountSequenceDiagramInto` for standalone / embedded mount targets
## - `openSequenceDiagramPane` helper to open the pane on demand in multi-process
##   sessions without altering default single-process layouts.

import
  std/options,
  ui_imports,
  ../[ types, communication ]

import isonim/core/[signals, computation, owner]

when defined(js):
  import isonim/web/dom_api as isonim_dom
  import isonim/web/web_renderer

import ../viewmodel/session_vm
import ../viewmodel/viewmodels/sequence_diagram_vm
import ../viewmodel/views/isonim_sequence_diagram_view
import ./panel_host

proc activeSequenceDiagramVM(): SequenceDiagramVM =
  let session = panelSession()
  if session.isNil: nil
  else: session.sequenceDiagramVM

proc moveSequenceSelection(delta: int; absolute = false) =
  let vm = activeSequenceDiagramVM()
  if vm.isNil:
    return
  let edges = vm.windowEdges.val
  if edges.len == 0:
    return
  let firstIdx = edges[0].index
  let lastIdx = edges[^1].index
  let current = vm.selectedEdgeIndex.val.get(firstIdx)
  let next = if absolute: delta else: current + delta
  vm.selectedEdgeIndex.val = some(clamp(next, firstIdx, lastIdx))

method onUp*(self: SequenceDiagramComponent) {.async.} =
  moveSequenceSelection(-1)

method onDown*(self: SequenceDiagramComponent) {.async.} =
  moveSequenceSelection(1)

method onGotoStart*(self: SequenceDiagramComponent) {.async.} =
  moveSequenceSelection(0, absolute = true)

method onGotoEnd*(self: SequenceDiagramComponent) {.async.} =
  let vm = activeSequenceDiagramVM()
  if not vm.isNil and vm.totalCount.val > 0:
    moveSequenceSelection(vm.totalCount.val - 1, absolute = true)

method onEnter*(self: SequenceDiagramComponent) {.async.} =
  let vm = activeSequenceDiagramVM()
  if not vm.isNil and vm.selectedEdgeIndex.val.isSome:
    vm.jumpToEdgeSender(vm.selectedEdgeIndex.val.get)

method restart*(self: SequenceDiagramComponent) =
  let vm = activeSequenceDiagramVM()
  if not vm.isNil:
    vm.reset()

method register*(self: SequenceDiagramComponent, api: MediatorWithSubscribers) =
  self.api = api

proc registerSequenceDiagramComponent*(component: SequenceDiagramComponent,
                                       api: MediatorWithSubscribers) {.exportc.} =
  component.register(api)

when defined(js):
  proc mountSequenceDiagramInto*(host: isonim_dom.Element;
                                 vm: SequenceDiagramVM): proc() =
    ## Mount the Sequence Diagram IsoNim view into `host` and return its disposer.
    var disposeFn: proc() = proc() = discard
    createRoot proc(dispose: proc()) =
      disposeFn = dispose
      let r = WebRenderer()
      let panel = renderSequenceDiagramPanel[WebRenderer, isonim_dom.Element](r, vm)
      r.clearChildren(host)
      r.appendChild(host, panel)
    disposeFn
else:
  proc mountSequenceDiagramInto*(host: pointer; vm: SequenceDiagramVM): proc() =
    proc() = discard
