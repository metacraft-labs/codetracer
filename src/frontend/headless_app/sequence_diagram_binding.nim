## headless_app/sequence_diagram_binding.nim — Headless shell binding for the
## multi-process Sequence Diagram (`Content.SequenceDiagram`).
##
## Connects `HeadlessSessionSlot` (from `headless_app`) to the session's shared
## `SequenceDiagramVM`, wires bidirectional chronological scroll sync with
## `EventLogVM` (`wireTimelineScrollSync`), and keeps `CalltraceVM`'s Process
## Picker in lockstep (`syncCalltraceProcessPicker`).
##
## All frontend surfaces (IsoNim Web/Electron, GPUI `sequence_diagram_leaf.nim`,
## TUI `sequence_diagram_view.nim`, and native headless builds) bind to the
## exact same `SequenceDiagramVM` instance without duplicating client state.

import std/[json, options]

import codetracer_embed
import ./headless_app
import ../../common/types

const
  SequenceDiagramContent* = Content.SequenceDiagram
    ## Canonical desktop `Content` ordinal (`50`) for the Sequence Diagram pane.
  SequenceDiagramComponentLabel* = "sequenceDiagramComponent-0"
    ## Component state label used by GoldenLayout / desktop host bridges.

type
  SequenceDiagramPaneBinding* = ref object
    ## Live headless binding uniting a `HeadlessSessionSlot` with its
    ## `SequenceDiagramVM`, sibling `EventLogVM`, and `CalltraceVM` Process Picker.
    slot*: HeadlessSessionSlot
    vm*: SequenceDiagramVM
    eventLogVM*: EventLogVM
    calltraceVM*: CalltraceVM

proc isSequenceDiagramContent*(content: Content): bool =
  ## True when `content` identifies the multi-process Sequence Diagram pane.
  content == SequenceDiagramContent

proc isSequenceDiagramContentOrdinal*(ordinal: int): bool =
  ## True when a raw `componentState.content` ordinal names `Content.SequenceDiagram`.
  ordinal == ord(SequenceDiagramContent)

proc sequenceDiagramComponentJson*(): JsonNode =
  ## GoldenLayout component descriptor for `Content.SequenceDiagram` matching
  ## `desktop_panes.nim` conventions.
  %*{
    "type": "component",
    "componentType": "genericUiComponent",
    "componentState": {
      "id": 0,
      "label": SequenceDiagramComponentLabel,
      "content": ord(SequenceDiagramContent),
    },
    "title": "Sequence Diagram",
  }

proc sequenceDiagramVM*(slot: HeadlessSessionSlot): SequenceDiagramVM =
  ## Return the slot's shared `SequenceDiagramVM`, or nil when the session is
  ## not yet ready (`initializePanelViewModels` has not run).
  if slot.isNil or slot.session.isNil or slot.session.session.isNil:
    return nil
  slot.session.session.sequenceDiagramVM

proc sequenceDiagramIsLive*(slot: HeadlessSessionSlot): bool =
  ## True when `slot` owns a live `SequenceDiagramVM`.
  not slot.sequenceDiagramVM().isNil

proc attachSequenceDiagramSession*(slot: HeadlessSessionSlot): SequenceDiagramPaneBinding =
  ## Bind `Content.SequenceDiagram` on `slot`, ensuring:
  ## 1. Bidirectional `SequenceDiagramVM <-> EventLogVM` scroll sync is wired.
  ## 2. `CalltraceVM`'s Process Picker mirrors `SessionViewModel.processTree`.
  ## 3. Cross-process click/keyboard jumps route through `SessionViewModel.onSwitchProcess`
  ##    with `runToEntry = false` (no redundant `ct/run-to-entry` ahead of `ct/goto-ticks`).
  if slot.isNil or slot.session.isNil or slot.session.session.isNil:
    return nil
  let session = slot.session.session
  if session.sequenceDiagramVM.isNil:
    return nil

  session.wireTimelineScrollSync()
  session.syncCalltraceProcessPicker()

  if session.sequenceDiagramVM.onSwitchProcessProc.isNil:
    let s = session
    session.sequenceDiagramVM.onSwitchProcessProc = proc(recordingId: string) =
      s.onSwitchProcess(recordingId, runToEntry = false)

  SequenceDiagramPaneBinding(
    slot: slot,
    vm: session.sequenceDiagramVM,
    eventLogVM: session.eventLogVM,
    calltraceVM: session.calltraceVM,
  )

proc mountSequenceDiagramPane*(slot: HeadlessSessionSlot): SequenceDiagramPaneBinding =
  ## A native front-end opening the pane. The desktop's mount of
  ## `Content.SequenceDiagram` (`ui/panel_host.nim`) installs the jump's
  ## process switch inline (`onSwitchProcess(…, runToEntry = false)`, when
  ## no host set one), follows the debugger's moves for the playhead and
  ## asks for the first window, anchored at the current step while the pane
  ## follows the playhead. This does the same, installing the switch through
  ## `attachSequenceDiagramSession` — which ALSO wires the Sequence Diagram
  ## and the Event Log's scroll sync (`wireTimelineScrollSync`, which the
  ## desktop's mount does not) and copies the process list into the Call
  ## Trace's picker (`syncCalltraceProcessPicker`, which the desktop gets
  ## from `setProcessTree` alone). Nil while the session has no
  ## `SequenceDiagramVM` (not launched yet).
  result = slot.attachSequenceDiagramSession()
  if result.isNil:
    return
  let session = slot.session.session
  result.vm.followDebuggerMoves(session.activeProcessRecordingId)
  result.vm.fetchWindow(0, SequenceDefaultWindowCount,
                        anchorToCurrentStep = result.vm.followPlayhead.val)

proc moveSequenceSelection*(vm: SequenceDiagramVM; delta: int;
                            absolute = false): Option[int] =
  ## The desktop component's selection move (`ui/sequence_diagram.nim`,
  ## `moveSequenceSelection`, behind its `onUp` / `onDown` / `onGotoStart` /
  ## `onGotoEnd`), for the native front-ends: by `delta` from the selected
  ## message — from the loaded window's first one when none is — or to
  ## `delta` itself when `absolute`, clamped to the LOADED window. The new
  ## selection, or none (nothing changed) while no window is loaded.
  if vm.isNil:
    return none(int)
  let edges = vm.windowEdges.val
  if edges.len == 0:
    return none(int)
  let firstIdx = edges[0].index
  let lastIdx = edges[^1].index
  let current = vm.selectedEdgeIndex.val.get(firstIdx)
  let next = if absolute: delta else: current + delta
  result = some(clamp(next, firstIdx, lastIdx))
  vm.selectedEdgeIndex.val = result

proc setSessionProcesses*(binding: SequenceDiagramPaneBinding;
                          entries: openArray[ProcessTreeEntry];
                          activeRecordingId: string = "") =
  ## Populate the multi-process session roster through `SessionViewModel` so
  ## `CalltraceVM` Process Picker and `SequenceDiagramVM.activeProcessId` stay
  ## synchronized in lockstep.
  if binding.isNil or binding.slot.isNil or binding.slot.session.isNil or
     binding.slot.session.session.isNil:
    return
  let session = binding.slot.session.session
  session.setProcessTree(entries)
  if activeRecordingId.len > 0 and
     activeRecordingId != session.activeProcessRecordingId.val:
    session.onSwitchProcess(activeRecordingId, runToEntry = false)
  if not session.sequenceDiagramVM.isNil:
    session.sequenceDiagramVM.activeProcessId.val = session.activeProcessRecordingId.val

proc selectProcess*(binding: SequenceDiagramPaneBinding; recordingId: string;
                    runToEntry: bool = true) =
  ## Switch active process via the shared `SessionViewModel` + `CalltraceVM`
  ## Process Picker path.
  if binding.isNil or binding.slot.isNil or binding.slot.session.isNil or
     binding.slot.session.session.isNil:
    return
  let session = binding.slot.session.session
  if not session.calltraceVM.isNil and runToEntry:
    session.calltraceVM.selectProcess(recordingId)
  else:
    session.onSwitchProcess(recordingId, runToEntry = runToEntry)
  if not session.sequenceDiagramVM.isNil:
    session.sequenceDiagramVM.activeProcessId.val = session.activeProcessRecordingId.val
