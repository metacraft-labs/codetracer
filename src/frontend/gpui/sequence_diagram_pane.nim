## gpui/sequence_diagram_pane.nim — the GPUI window's multi-process Sequence
## Diagram pane (`paneSequenceDiagram`, the desktop's
## `Content.SequenceDiagram`): what `gpui/main.nim` holds for it and does with
## it, kept out of the window's module so a suite can drive exactly the code
## the window runs (`tests/test_gpui_sequence_diagram_pane.nim`).
##
## The pane is the shared `SequenceDiagramVM` of the shown session, drawn by
## `sequence_diagram_leaf`; this module adds only the window's half:
##
##   * BINDING, when the pane is on screen: `mountSequenceDiagramPane` (a
##     jump switching the process through `SessionViewModel.onSwitchProcess`,
##     the playhead following the debugger and the first window fetched, as
##     the desktop's mount in `ui/panel_host.nim` does; plus the Event Log
##     scroll sync and the picker copy `attachSequenceDiagramSession` adds),
##     again whenever the window shows a session whose ViewModel is another
##     one;
##   * A PRESS, resolved by the leaf's hit test and applied by it (a sender
##     or receiver end jumps to that process at that moment, a counter steps,
##     a participant filters, the scrubber scrubs);
##   * THE KEYS the desktop's component takes (`ui/sequence_diagram.nim`:
##     `onUp`, `onDown`, `onGotoStart`, `onGotoEnd`, `onEnter`), which the
##     router delivers as the list table's operations, since the pane is a
##     list pane (`scope_path.ListPaneKinds`). Nothing else is bound: the
##     desktop binds nothing else on this pane.

import std/options

import isonim_gpui/renderer

import codetracer_embed
import headless_app/headless_app
import headless_app/sequence_diagram_binding
import ./window_geometry
import ./sequence_diagram_leaf

type
  GpuiSequenceDiagram* = object
    ## The window's Sequence Diagram: the session binding and the leaf's
    ## viewport (first visible row, a held scrubber).
    binding*: SequenceDiagramPaneBinding
    pane*: GSequenceDiagramPane

proc initGpuiSequenceDiagram*(): GpuiSequenceDiagram =
  GpuiSequenceDiagram(pane: initGSequenceDiagramPane())

proc diagramVM*(s: GpuiSequenceDiagram): SequenceDiagramVM =
  ## The bound session's `SequenceDiagramVM`, or nil before the pane opened.
  if s.binding.isNil: nil else: s.binding.vm

proc bindSequenceDiagram*(s: var GpuiSequenceDiagram;
                          slot: HeadlessSessionSlot): bool =
  ## Bind the pane to `slot`'s session, as the desktop does when the pane
  ## mounts. Called while the pane is on screen; binds once per session
  ## ViewModel, so a window that switched to another session binds that one.
  ## True when it (re)bound.
  if slot.isNil or not slot.sequenceDiagramIsLive():
    s.binding = nil
    return false
  if not s.binding.isNil and s.binding.vm == slot.sequenceDiagramVM():
    return false
  s.binding = slot.mountSequenceDiagramPane()
  s.pane = initGSequenceDiagramPane()
  not s.binding.isNil

proc drawSequenceDiagramPane*(r: GpuiRenderer; el: GpuiElement;
                              s: GpuiSequenceDiagram; body: PxRect): bool =
  ## Draw the pane into `el` from the bound ViewModel. False when there is
  ## nothing to draw it from or nowhere to draw it.
  if el.isNil or s.diagramVM.isNil or body.w <= 0 or body.h <= 0:
    return false
  drawSequenceDiagram(r, el, s.diagramVM, s.pane, body)

proc pressSequenceDiagram*(s: var GpuiSequenceDiagram; body: PxRect;
                           x, y: int): bool =
  ## A press at window pixel `(x, y)`: the leaf's hit, applied by the leaf;
  ## on the scrubber, the view moves (held on the thumb). Every press on the
  ## pane is the pane's.
  let vm = s.diagramVM
  if vm.isNil or body.w <= 0 or not body.contains(x, y):
    return false
  let hit = sequenceDiagramHitAt(vm, s.pane, body, x, y)
  case hit.kind
  of gsdTrack, gsdThumb:
    s.pane.dragging = hit.kind == gsdThumb
    scrubSequenceDiagram(s.pane, vm, body, y, dragging = s.pane.dragging)
  else:
    discard applySequenceDiagramHit(s.pane, vm, body, hit)
  true

proc dragSequenceDiagram*(s: var GpuiSequenceDiagram; body: PxRect;
                          y: int): bool =
  ## The held scrubber thumb follows the pointer. False when none is held.
  if not s.pane.dragging or s.diagramVM.isNil:
    return false
  scrubSequenceDiagram(s.pane, s.diagramVM, body, y, dragging = true)
  true

proc releaseSequenceDiagram*(s: var GpuiSequenceDiagram): bool =
  ## The press that held the thumb ended. False when none was held.
  if not s.pane.dragging:
    return false
  s.pane.dragging = false
  true

proc sequenceDiagramOperation*(s: var GpuiSequenceDiagram; body: PxRect;
                               operation: string): bool =
  ## A list operation the router resolved while the pane has the focus, as
  ## the desktop's component takes its keys (`ui/sequence_diagram.nim`): the
  ## next / previous message (`onDown` / `onUp`; the modal bases' `j` / `k`
  ## arrive as the editor's line scrolls, which a list pane reads as its
  ## rows), the first / last (`onGotoStart` / `onGotoEnd`) — each moved by
  ## the desktop's own rule (`moveSequenceSelection`: from the loaded
  ## window's first message when none is selected, clamped to the loaded
  ## window) and then scrolled into view — and Enter (`onEnter`), a jump to
  ## the selected message's sender, through the leaf. Answers whether the
  ## operation was the pane's.
  let vm = s.diagramVM
  if vm.isNil:
    return false
  let moved =
    case operation
    of "list.focus-next", "editor.scroll-line-down":
      vm.moveSequenceSelection(1)
    of "list.focus-previous", "editor.scroll-line-up":
      vm.moveSequenceSelection(-1)
    of "list.focus-first":
      vm.moveSequenceSelection(0, absolute = true)
    of "list.focus-last":
      if vm.totalCount.val > 0:
        vm.moveSequenceSelection(vm.totalCount.val - 1, absolute = true)
      else: none(int)
    of "list.activate":
      return handleSequenceDiagramKey(s.pane, vm, body, "Enter")
    else:
      return false
  if moved.isNone:
    return false
  s.pane.revealPosition(vm, body, moved.get)
  true

const SequenceDiagramOperations* = [
  "list.focus-next", "list.focus-previous", "list.focus-first",
  "list.focus-last", "list.activate", "editor.scroll-line-down",
  "editor.scroll-line-up"]
  ## The operations `sequenceDiagramOperation` takes — the pane table's rows.
