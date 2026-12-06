## test_zgui_editor_frame.nim — the zgui app's source editor
## (`app/zgui_editor_frame`), drawn through zgui as the desktop's shared
## editor draws it.
##
## The cases hold:
##
##   * the whole file is the document: the frame draws the viewport's lines
##     as `.view-line`s, the stopped line carries the desktop's `on on-<n>`
##     overlay and the gutter's execution arrow, a breakpoint row its
##     glyph-margin class, and a line the flow did not take `line-flow-skip`;
##   * revealing the stopped line scrolls it into the centre of the viewport;
##   * a press resolves to the line and column under it, read off the spans
##     the frame drew;
##   * a file far longer than the viewport draws only the viewport's lines.
##
## Everything is the shipped module over zgui's real renderer, headless.

import std/[os, strutils, unittest]
import ../../../common/assertion_tally

import isonim_zgui/[bindings, renderer, testing]

import ../app/zgui_editor_frame
from ../../viewmodel/editing_core import caretLine, caretColumn
import ../../view_vocabulary/editor_frame_view
import ../../../common/view_vocabulary/editor_rows

var countedAssertions = 0
const ExpectedAssertions = 17

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc allWithClass(node: ZguiNode; class: string; found: var seq[ZguiNode]) =
  if (" " & node.getAttribute("class") & " ").contains(" " & class & " "):
    found.add node
  for i in 0 ..< node.childCount:
    allWithClass(node.nthChild(i), class, found)

proc withClass(node: ZguiNode; class: string): seq[ZguiNode] =
  allWithClass(node, class, result)

const MonacoSheet = "third_party/monaco-editor/min/vs/editor/editor.main.css"

proc editorCss(): string =
  let monaco = currentSourcePath().parentDir / "../../../public" / MonacoSheet
  (if fileExists(monaco): readFile(monaco) else: "") & "\n" & editorFrameStylesheet() &
    "\n.host{width:900px;height:400px;position:relative;overflow:hidden}"

proc program(lines: int): string =
  for i in 1 .. lines: result.add "fn f" & $i & "() { let x = " & $i & "; }\n"

const W = 900
const H = 400

suite "the zgui app's editor, drawn as the shared editor":

  test "the stopped line, a breakpoint and an untaken line, as the desktop draws them":
    var host: ZguiNode
    var f: ZguiEditorFrame
    openHeadless(float32(W), float32(H), editorCss(), zrNowhere, proc(root: ZguiNode) =
      let r = ZguiRenderer()
      host = r.createElement("div")
      r.setAttribute(host, "class", "host")
      r.appendChild(root, host)
      f = newZguiEditorFrame(r, host, dark = true))
    try:
      discard settle()
      f.showFile("/src/main.rs", program(60))
      f.showFacts([
        EditorRow(line: 40, held: true, pointer: eptExecution),
        EditorRow(line: 38, held: true, mark: emBreakpoint),
        EditorRow(line: 41, held: true, flow: efsNotTaken)])
      f.setCaret(40, 1)
      # 1-based in: the caret is on line 40 (1-based) at its first column.
      ck f.model.doc.caretLine() == 40
      ck f.model.doc.caretColumn() == 0   # 0-based cluster column
      f.revealLine(40, H)
      f.draw(W, H)
      discard settle()
      let lines = f.drawnLines
      ck 40 in lines and 1 notin lines
      ck lines.len < 60
      ck withClass(host, "view-line").len >= lines.len
      # The stopped line: the overlay class and the arrow, on that line only.
      ck withClass(host, "on-40").len == 1
      ck withClass(host, "gutter-highlight-active").len == 1
      ck withClass(host, "gutter-glyph-breakpoint").len == 1
      ck withClass(host, "line-flow-skip").len >= 1
      # Revealed in the centre: the stopped line's row is in the middle third.
      let row = f.lineElementsOf(40)
      ck row.len == 1
      let b = borderBox(row[0])
      ck b.ok and float(b.y) > float(H) / 3.0 - 20.0 and float(b.y) < 2.0 * float(H) / 3.0
      # A press on the stopped line's text: that line, a column inside it.
      let at = f.positionAt(float(b.x) + 60.0, float(b.y) + float(b.h) / 2.0)
      ck at.line == 40
      ck at.column > 1 and at.column < 40
      # Below the last drawn line: no line.
      ck f.positionAt(10.0, float(H) + 50.0).line == 0
    finally:
      closeHeadless()

  test "a file far longer than the viewport draws only the viewport's lines":
    var host: ZguiNode
    var f: ZguiEditorFrame
    openHeadless(float32(W), float32(H), editorCss(), zrNowhere, proc(root: ZguiNode) =
      let r = ZguiRenderer()
      host = r.createElement("div")
      r.setAttribute(host, "class", "host")
      r.appendChild(root, host)
      f = newZguiEditorFrame(r, host, dark = true))
    try:
      discard settle()
      f.showFile("/src/big.rs", program(200_000))
      f.showFacts([EditorRow(line: 150_000, held: true, pointer: eptExecution)])
      f.revealLine(150_000, H)
      f.draw(W, H)
      discard settle()
      ck 150_000 in f.drawnLines
      ck f.drawnLines.len < 40
      ck withClass(host, "view-line").len < 40
    finally:
      closeHeadless()

  whenEveryTestRan "the suite ran every assertion":
    check countedAssertions == ExpectedAssertions
