## test_zgui_word_wrap.nim — soft word wrap in the zgui front end's editor
## (codetracer-pm GUI/Editor-Word-Wrap.md §4.5), drawn through the shared
## editor's frame as the desktop draws it: a wrapping line's display rows,
## its number once in the gutter, the caret on the row holding its column,
## and a press on a continuation row landing in that row's text.
##
## Run (needs the isonim-zgui shim on the library path, as `just test-zgui`
## puts it):
##   nim c -r --path:src/frontend/viewmodel src/frontend/zgui/tests/test_zgui_word_wrap.nim
##
## No mocks: the window's editor pane as `renderLeaves` builds it, a real
## surface over real text, the shipped frame, and zgui's own headless
## document and pointer dispatch. `fileText` is the window's own seam for the
## source service's whole text; here it answers with the test's text, the one
## stand-in, and not a mock: it is the value the service would hand over.

import std/[json, os, strutils, unittest]
import ../../../common/assertion_tally

import isonim_zgui/[bindings, renderer, testing]

import ../../gpui/app/shell
import ../../gpui/app/dock_projection
import ../../view_vocabulary/editor_surface
import ../../view_vocabulary/editor_frame_view
import ../app/[zgui_editor_frame, zgui_leaves]

var countedAssertions = 0
const ExpectedAssertions = 13

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  Path = "main.py"
  LongLine = "s = \"alpha bravo charlie delta echo foxtrot golf hotel india " &
             "juliet kilo lima mike november oscar papa quebec romeo sierra tango\""
  Text = "x = 1\n" & LongLine & "\ny = 2\n"
  Pieces = ["s = \"alpha bravo charlie delta echo ",
            "foxtrot golf hotel india juliet kilo ",
            "lima mike november oscar papa quebec ",
            "romeo sierra tango\""]
  MonacoSheet = "third_party/monaco-editor/min/vs/editor/editor.main.css"

proc surfaceOf(text: string): EditorSurface =
  editorSurfaceForProject(Path, text, ZguiMedium, false,
                          viewportTop = 1, viewportHeight = 10)

proc css(): string =
  let monaco = currentSourcePath().parentDir / "../../../public" / MonacoSheet
  ZguiLeavesCss & "\n" & (if fileExists(monaco): readFile(monaco) else: "") &
    "\n" & editorFrameStylesheet()

proc shown(n: ZguiNode): string =
  ## A row's text as read (the frame draws a blank as a no-break space).
  textContent(n).replace(" ", " ")

suite "a wrapping line in the editor's frame":
  test "four display rows, one number, the caret and a press on its row":
    var root: ZguiNode
    openHeadless(900, 400, css(), zrNowhere, proc(n: ZguiNode) = root = n)
    try:
      let r = ZguiRenderer()
      let z = renderLeaves(r, GpuiLeafSet(leaves: @[GpuiLeaf(kind: glkBuiltin,
          paneId: $paneEditor, builtin: paneEditor, title: "Editor")]),
        DockProjection(status: dpsProjected,
                       state: %*{"center": {"panel_name": $paneEditor}}), noNode)
      root.mount(z.root)
      discard settle()
      z.fileText = proc(path: string): tuple[ok: bool; text: string] =
        (path == Path, if path == Path: Text else: "")
      z.wrapColumns = 40
      z.caret = zgui_leaves.EditorCaret(line: 2, column: Pieces[0].len + 6)
      var pressed: tuple[line, column: int]
      z.onEditorPress = proc(line, column: int) = pressed = (line, column)
      z.updateEditor(surfaceOf(Text))
      discard settle()
      z.updateEditor(surfaceOf(Text))   # the frame drawn at the measured cell
      discard settle()
      let f = z.editor.frame
      ck z.editor.frameActive
      let rows = f.lineElementsOf(2)
      ck rows.len == 4
      if rows.len == 4:
        for k in 0 ..< 4: ck rows[k].shown == Pieces[k]
      ck f.lineElementsOf(1).len == 1 and f.lineElementsOf(3).len == 1
      # One gutter row per line: the number is not repeated on a
      # continuation row.
      ck f.nodes.gutterRows.len == f.last.frame.lines.len
      # The caret: on the second display row, not the line's first.
      let caret = f.layers.cursorsLayer.nthChild(0)
      let cb = borderBox(caret)
      let second = borderBox(rows[1])
      ck cb.ok and cb.y >= second.y and cb.y < second.y + second.h
      # A press on the continuation row lands in that row's text: past the
      # first row's end, no further than the second row's.
      rows[1].fireEvent("click")
      ck pressed.line == 2
      ck pressed.column > Pieces[0].len
      ck pressed.column <= Pieces[0].len + Pieces[1].len + 1
      # Off again: the line is one row.
      z.wrapColumns = 0
      z.updateEditor(surfaceOf(Text))
      discard settle()
      ck f.lineElementsOf(2).len == 1
    finally:
      closeHeadless()

whenEveryTestRan "the declared count was reached":
  check countedAssertions == ExpectedAssertions
