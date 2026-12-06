## test_zgui_word_wrap.nim — soft word wrap in the zgui front end's editor
## (codetracer-pm GUI/Editor-Word-Wrap.md §4.5): the display rows
## `zgui_leaves.updateEditor` draws while the shown file wraps, the number on
## a line's first row only, the caret on the row holding its column, and a
## press on a continuation row landing in that row's text.
##
## Run (needs the isonim-zgui shim on the library path, as `just test-zgui`
## puts it):
##   nim c -r --path:src/frontend/viewmodel src/frontend/zgui/tests/test_zgui_word_wrap.nim
##
## No mocks: a real surface over real text, the shipped leaves, zgui's own
## headless document and its own pointer dispatch.

import std/[strutils, unittest]
import ../../../common/assertion_tally

import isonim_zgui/[renderer, testing]

import ../../view_vocabulary/editor_surface
import ../app/zgui_leaves

var countedAssertions = 0
const ExpectedAssertions = 26

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  LongLine = "s = \"alpha bravo charlie delta echo foxtrot golf hotel india " &
             "juliet kilo lima mike november oscar papa quebec romeo sierra tango\""
  Text = "x = 1\n" & LongLine & "\ny = 2\n"
  Pieces = ["s = \"alpha bravo charlie delta echo ",
            "foxtrot golf hotel india juliet kilo ",
            "lima mike november oscar papa quebec ",
            "romeo sierra tango\""]

proc surfaceOf(text: string): EditorSurface =
  editorSurfaceForProject("main.py", text, ZguiMedium, false,
                          viewportTop = 1, viewportHeight = 10)

proc textOf(r: ZguiRenderer; n: ZguiNode): string =
  textContent(n)

proc childWithClass(r: ZguiRenderer; n: ZguiNode; cls: string): ZguiNode =
  var c = r.firstChild(n)
  while not c.isNil:
    if getAttribute(c, "class") == cls: return c
    let deeper = r.childWithClass(c, cls)
    if not deeper.isNil: return deeper
    c = r.nextSibling(c)
  noNode

suite "the rows of a wrapped line":
  test "unwrapped, every surface row is drawn whole":
    let w = wrappedSurface(surfaceOf(Text), 0)
    ck w.rows.len == 3
    ck w.parts[1] == (0, 1, 0)

  test "at 40 columns the long line is four pieces, broken after blanks":
    let w = wrappedSurface(surfaceOf(Text), 40)
    ck w.rows.len == 6
    for k in 0 ..< 4:
      ck w.rows[1 + k].text == Pieces[k]
      ck w.parts[1 + k].part == k
    ck w.parts[2].startCol == Pieces[0].len

suite "the editor drawn headless":
  test "the number is on the first row, the caret on its column's row":
    var root: ZguiNode
    openHeadless(900, 400, ZguiLeavesCss, zrNowhere, proc(n: ZguiNode) = root = n)
    try:
      let r = ZguiRenderer()
      let el = r.createElement("div")
      let rowsEl = r.createElement("div")
      r.appendChild(el, rowsEl)
      root.mount(el)
      let z = ZguiLeaves(renderer: r, editor: EditorHost(el: el, rowsEl: rowsEl))
      z.wrapColumns = 40
      z.caret = EditorCaret(line: 2, column: Pieces[0].len + 6)
      var pressed: tuple[line, column: int]
      z.onEditorPress = proc(line, column: int) = pressed = (line, column)
      addListener(rowsEl, "click", proc(ev: ZguiEvent): uint32 =
        if z.editorPressAt(ev): 1'u32 else: 0'u32)
      z.updateEditor(surfaceOf(Text))
      discard settle()
      ck z.editor.rowEls.len == 6
      let first = z.editor.rowEls[1]
      let second = z.editor.rowEls[2]
      ck getAttribute(first, "data-ct-wrap-row") == "0/4"
      ck getAttribute(second, "data-ct-wrap-row") == "1/4"
      ck getAttribute(second, "data-ct-wrap-start") == $Pieces[0].len
      ck r.textOf(r.childWithClass(first, "ct-num")) == "2"
      ck r.textOf(r.childWithClass(second, "ct-num")) == ""
      # The caret: on the second row, 6 columns into it.
      ck z.editor.carets[2] == 6
      ck z.editor.carets[1] == 0
      ck not r.childWithClass(second, "ct-caret").isNil
      # A press on the continuation row lands in that row's text: a column
      # of the line past the first row's end.
      second.fireEvent("click")
      ck pressed.line == 2
      ck pressed.column > Pieces[0].len
      ck pressed.column <= Pieces[0].len + Pieces[1].len + 1
      # Off again: three rows, no wrap attribute.
      z.wrapColumns = 0
      z.updateEditor(surfaceOf(Text))
      ck z.editor.rowEls.len == 3
      ck getAttribute(z.editor.rowEls[1], "data-ct-wrap-row") == ""
    finally:
      closeHeadless()

whenEveryTestRan "the declared count was reached":
  check countedAssertions == ExpectedAssertions
