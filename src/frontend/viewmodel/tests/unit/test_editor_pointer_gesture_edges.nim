## test_editor_pointer_gesture_edges.nim -- the edges of the editor's pointer
## model (`viewmodel/input/editor_pointer`, with its `click_counter`) that the
## terminal and the GPUI window share, on the C and JS backends.
##
## What is pinned, each a behaviour that a mutation of the module once got
## past:
##
##   * the multi-click interval is inclusive: a press exactly one interval
##     after the previous one still counts on (a double click, not a new
##     single click);
##   * Alt + click on the glyph column toggles the breakpoint's enabled state,
##     as VS Code's does, instead of removing the breakpoint;
##   * held modifiers name their row: Ctrl + Alt is its own set, so a
##     Ctrl + Alt press jumps into the call rather than to the line;
##   * a right press keeps a selection it lands inside (the menu's Copy is
##     about it) and otherwise moves the caret to the press first;
##   * motion extends a selection only while a selecting press is held: after
##     the release, or after a press that selects nothing (the glyph column),
##     it is no drag at all.
##
## No mocks: a real `EditingDocument` over a small fixture, driven through
## `pressEditor` / `dragEditor` / `releaseEditor`, as a front-end drives it.

import std/unittest

import ../../editing_core
import ../../input/editor_pointer
import ../../keymap/editing_keymap

const
  Fixture =
    "snake_case_name = other.attr(x)\n" & # 1
    "    indented\n" &                    # 2
    "a == b and p->q\n" &                 # 3
    "a.b\n" &                             # 4
    "last line no terminator"             # 5
  Interval = int64(DefaultMultiClickIntervalMs)

proc doc(text = Fixture): EditingDocument =
  initEditingDocument("/f.txt", text, bkCua)

proc off(d: EditingDocument; line, col: int): int =
  ## Byte offset of 1-based `line`, 0-based byte `col`.
  let ls = d.lines
  var o = 0
  for i in 0 ..< line - 1: o += ls[i].len + 1
  o + col

proc hitAt(d: EditingDocument; line, col: int; element = peText): PointerHit =
  PointerHit(element: element, line: line, offset: d.off(line, col),
             displayColumn: col)

proc pressAt(d: EditingDocument; t: int64; line, col: int; mods = pmNone;
             button = pbLeft; element = peText): PointerPress =
  PointerPress(timeMs: t, button: button, mods: mods,
               hit: d.hitAt(line, col, element), documentId: d.path,
               platformCount: NoPlatformCount)

proc press(g: var EditorPointerState; d: var EditingDocument; t: int64;
           line, col: int; mods = pmNone; button = pbLeft;
           element = peText): PointerAction =
  ## A press and its release.
  result = g.pressEditor(d, d.pressAt(t, line, col, mods, button, element))
  g.releaseEditor()

proc selected(d: EditingDocument): string =
  let r = d.state.selection.mainRange
  d.state.doc[r.rangeFrom ..< r.rangeTo]

proc at(c: var ClickCounter; t: int64): int =
  ## A press at time `t` on one place, then its release: the count it got.
  result = c.observe(ClickPress(timeMs: t, button: 0, element: "e", line: 1,
                                position: 5,
                                platformCount: NoPlatformCount)).count
  c.noteRelease()

suite "the multi-click interval is inclusive":
  test "a press exactly one interval after the previous one counts on":
    var c: ClickCounter
    check c.at(0) == 1
    check c.at(Interval) == 2
    check c.at(2 * Interval) == 3
    # More than the interval since the previous press: a new first press.
    check c.at(3 * Interval + 1) == 1

  test "the same holds for the interval the user set":
    var c = ClickCounter(intervalMs: 600)
    check c.at(0) == 1
    check c.at(600) == 2
    check c.at(1201) == 1

  test "a second press on the text one interval later selects the word":
    var d = doc()
    var g: EditorPointerState
    check g.press(d, 0, 1, 2).operation == poCaret
    let second = g.press(d, Interval, 1, 2)
    check second.count == 2
    check second.operation == poSelectWord
    check d.selected == "snake_case_name"

suite "Alt on the glyph column toggles the breakpoint's enabled state":
  test "the table's row for it is the enabled-state toggle":
    check pointerOperation(peGutterGlyph, pmAlt, pbLeft, 1) == poSetEnabled
    # The CONTROL: the plain press on the column toggles the breakpoint.
    check pointerOperation(peGutterGlyph, pmNone, pbLeft, 1) == poToggleBreakpoint

  test "an Alt press hands the front-end the enabled-state toggle and selects nothing":
    var d = doc()
    var g: EditorPointerState
    let a = g.press(d, 0, 2, 0, mods = pmAlt, element = peGutterGlyph)
    check a.operation == poSetEnabled
    check a.effect == pfSetBreakpointEnabled
    check d.state.selection.mainRange.isEmpty
    check d.state.selection.mainRange.head == 0

suite "the held modifiers name the press's row":
  test "each set of modifiers a row is written for":
    check pointerModsOf(ctrl = false, alt = false, shift = false) == pmNone
    check pointerModsOf(ctrl = false, alt = false, shift = true) == pmShift
    check pointerModsOf(ctrl = false, alt = true, shift = false) == pmAlt
    check pointerModsOf(ctrl = false, alt = true, shift = true) == pmShiftAlt
    check pointerModsOf(ctrl = true, alt = false, shift = false) == pmCtrl
    check pointerModsOf(ctrl = true, alt = true, shift = false) == pmCtrlAlt

  test "Ctrl + Alt on the text jumps into the call, Ctrl alone to the line":
    var d = doc()
    var g: EditorPointerState
    let both = g.press(d, 0, 1, 2,
                       mods = pointerModsOf(ctrl = true, alt = true, shift = false))
    check both.effect == pfCallJump
    let ctrl = g.press(d, 1000, 1, 2,
                       mods = pointerModsOf(ctrl = true, alt = false, shift = false))
    check ctrl.effect == pfLineJump
    check d.state.selection.mainRange.isEmpty

suite "a right press and the selection its menu is about":
  test "a right press inside the selection keeps it":
    var d = doc()
    var g: EditorPointerState
    discard g.press(d, 0, 1, 19)       # a double click on `other`
    discard g.press(d, 100, 1, 19)
    check d.selected == "other"
    let a = g.press(d, 1000, 1, 20, button = pbRight)
    check a.effect == pfContextMenu
    check d.selected == "other"

  test "a right press outside the selection moves the caret to it first":
    var d = doc()
    var g: EditorPointerState
    discard g.press(d, 0, 1, 19)
    discard g.press(d, 100, 1, 19)
    check d.selected == "other"
    let a = g.press(d, 1000, 3, 1, button = pbRight)
    check a.effect == pfContextMenu
    check d.state.selection.mainRange.isEmpty
    check d.state.selection.mainRange.head == d.off(3, 1)

  test "with only a caret, a right press moves the caret to it":
    var d = doc()
    var g: EditorPointerState
    discard g.press(d, 0, 1, 2)
    check g.press(d, 1000, 4, 1, button = pbRight).effect == pfContextMenu
    check d.state.selection.mainRange.isEmpty
    check d.state.selection.mainRange.head == d.off(4, 1)

suite "motion extends only while a selecting press is held":
  test "after the release, motion is no drag and the selection stays":
    var d = doc()
    var g: EditorPointerState
    check g.pressEditor(d, d.pressAt(0, 1, 2)).effect == pfSelected
    # The CONTROL: while the press is held, motion extends from it.
    check g.dragEditor(d, d.hitAt(1, 6), 10)
    check d.selected == "ake_"
    g.releaseEditor()
    check not g.dragEditor(d, d.hitAt(3, 4), 20)
    check d.selected == "ake_"

  test "a press on the glyph column holds nothing, so motion after it selects nothing":
    var d = doc()
    var g: EditorPointerState
    let a = g.pressEditor(d, d.pressAt(0, 2, 0, element = peGutterGlyph))
    check a.effect == pfToggleBreakpoint
    # Still down, but the press selects nothing: no drag starts from it.
    check not g.dragEditor(d, d.hitAt(3, 4), 10)
    check d.state.selection.mainRange.isEmpty
    check d.state.selection.mainRange.head == 0
