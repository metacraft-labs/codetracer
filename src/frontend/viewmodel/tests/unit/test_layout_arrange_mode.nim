## test_layout_arrange_mode.nim — the arrange mode's policy
## (`headless_app/layout_arrange_mode`, Layout-Gestures §5.3), driven against
## a real `LayoutHistory` over CodeTracer's default layout, performing the
## effects the way a front end does.
##
##   * entering pushes the mode's layer; `r` pushes the resize layer above it;
##   * a resize session's steps are live, and `Enter` leaves ONE undo entry
##     that one undo takes back;
##   * `Escape` reverts the whole session and leaves nothing to redo;
##   * leaving the mode in the middle of a session keeps what was applied, as
##     one entry, and pops both layers;
##   * an event that means nothing in a state changes nothing.

import std/[json, options, unittest]
import ../../../../common/assertion_tally

import ct_docking_layout/[layout_model, layout_gestures]
import headless_app/codetracer_panes
import headless_app/layout_arrange_mode
import keymap/operation_catalogue

const ExpectedAssertions = 15

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc key(l: Layout): string = $saveLayout(l)

type FrontEnd = object
  ## What a front end keeps: the mode, its layers, its history.
  mode: ArrangeMode
  layers: seq[string]
  history: LayoutHistory

proc perform(f: var FrontEnd; ev: ArrangeEvent) =
  let s = f.mode.step(ev, f.history.mark)
  for e in s.effects:
    case e
    of efPushArrange: f.layers.add ArrangeTable
    of efPushResize: f.layers.add ArrangeResizeTable
    of efPopArrange, efPopResize: discard f.layers.pop()
    of efSquashSession: f.history.squashSince(s.sessionMark)
    of efRevertSession: f.history.revertTo(s.sessionMark)

proc growSteps(f: var FrontEnd; pane: PaneKind; n: int): int =
  ## `n` grow steps of `pane`'s region, towards whichever side has a divider.
  for _ in 0 ..< n:
    for d in Direction:
      let c = resizeStepFor(f.history.value, toPaneId(pane), d, 5.0)
      if c.isSome and f.history.dispatch(c.get).kind == loApplied:
        inc result
        break

proc newFrontEnd(): FrontEnd =
  FrontEnd(mode: initArrangeMode(), layers: @[],
           history: newLayoutHistory(defaultReplayLayoutValue()))

suite "Layout-Gestures §5.3: the arrange mode":

  test "enter, resize, keep: the session is one undo entry":
    var f = newFrontEnd()
    let start = key(f.history.value)
    f.perform(aeEnter)
    ck f.layers == @[ArrangeTable]
    f.perform(aeResize)
    ck f.layers == @[ArrangeTable, ArrangeResizeTable]
    ck f.growSteps(paneEditor, 3) == 3
    ck key(f.history.value) != start
    let grown = key(f.history.value)
    f.perform(aeKeep)
    ck f.layers == @[ArrangeTable]
    ck f.history.log.len == 1 and key(f.history.value) == grown
    ck f.history.undo() and key(f.history.value) == start

  test "Escape reverts the whole session":
    var f = newFrontEnd()
    let start = key(f.history.value)
    f.perform(aeEnter)
    f.perform(aeResize)
    discard f.growSteps(paneEditor, 2)
    f.perform(aeCancel)
    ck key(f.history.value) == start
    ck not f.history.canUndo and not f.history.canRedo
    ck f.mode.state == asArranging

  test "leaving mid-session keeps what was applied, as one entry":
    var f = newFrontEnd()
    f.perform(aeEnter)
    f.perform(aeResize)
    discard f.growSteps(paneEditor, 2)
    let grown = key(f.history.value)
    f.perform(aeUnboundKey)
    ck f.layers.len == 0 and not f.mode.isOpen
    ck f.history.log.len == 1 and key(f.history.value) == grown

  test "an event with no meaning in a state changes nothing":
    var m = initArrangeMode()
    ck m.step(aeResize, 0).effects.len == 0 and m.state == asClosed
    discard m.step(aeEnter, 0)
    ck m.step(aeEnter, 0).effects.len == 0 and m.state == asArranging
    ck operationEvent("layout.arrange-resize-keep") == (true, aeKeep)

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
