## test_zgui_find_marks.nim — the in-document find's matches on the zgui
## app's editor: `editor_find_classes.findMatchRequests` turned into the
## editor frame's decorations through `ZguiEditorFrame.setDecorationLayer`,
## drawn as the desktop draws them.
##
## The cases hold:
##
##   * with the find session open, every match on the drawn lines carries
##     Monaco's `findMatch` and the current one `currentFindMatch`, exactly
##     once; the requests are the session's own matches, cut at their line;
##   * stepping moves `currentFindMatch` to the next match;
##   * the find layer is replaced, not added to, and clearing it leaves the
##     replay's facts (the stopped line) in place;
##   * with the session closed nothing is requested.
##
## Everything is the shipped modules over zgui's real renderer, headless;
## the find session is the shared `FindVM`, opened on the frame's own
## document.

import std/[os, strutils, unittest]
import ../../../common/assertion_tally

import isonim_zgui/[bindings, renderer, testing]

import ../app/zgui_editor_frame
import ../../view_vocabulary/[editor_dom_frame, editor_find_classes, editor_frame_model,
                              editor_frame_view, find_widget_view]
import ../../viewmodel/editing_core
import ../../viewmodel/keymap/editing_keymap
import ../../viewmodel/viewmodels/find_vm
import ../../../common/view_vocabulary/editor_rows

var countedAssertions = 0
const ExpectedAssertions = 67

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

proc onLine(f: ZguiEditorFrame; mark: ZguiNode; line1: int): bool =
  ## Whether `mark` is drawn in `line1`'s row box.
  let rows = f.lineElementsOf(line1)
  let m = borderBox(mark)
  if rows.len == 0 or not m.ok: return false
  let b = borderBox(rows[0])
  b.ok and m.y >= b.y and m.y < b.y + b.h

proc visibleRequests(f: ZguiEditorFrame; s: var FindVM): seq[DecoRequest] =
  let lines = f.drawnLines
  f.model.ensureIndex()
  findMatchRequests(s, f.model.doc, f.model.index, lines[0] - 1, lines[^1] - 1)

suite "the find session's matches on the zgui app's editor":

  test "every match on the drawn lines, the current one distinct":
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
      f.showFacts([EditorRow(line: 3, held: true, pointer: eptExecution)])
      f.model.doc.moveCaretTo(0, 0)                  # line 1, column 1
      f.draw(W, H)
      discard settle()
      var s: FindVM
      discard s.openFind(f.model.doc, bkCua, "editor:/src/main.rs", false,
                         fsNone, 1, 0)
      discard s.setQuery(f.model.doc, "let")
      let reqs = f.visibleRequests(s)
      # One request per drawn line (each has one `let`), cut at the match.
      ck reqs.len == f.drawnLines.len
      var currents = 0
      for q in reqs:
        ck f.model.doc.state.doc[q.fromOffset ..< q.toOffset] == "let"
        if q.options.inlineClassName == CurrentFindMatchClass: inc currents
        else: ck q.options.inlineClassName == FindMatchClass
      ck currents == 1
      f.setDecorationLayer(FindDecorationLayer, reqs)
      f.draw(W, H)
      discard settle()
      ck withClass(host, CurrentFindMatchClass).len == 1
      ck withClass(host, FindMatchClass).len == reqs.len - 1
      # The current match is on line 1 (the first at or after the caret).
      ck f.onLine(withClass(host, CurrentFindMatchClass)[0], 1)
      # A step moves it to line 2; the layer is replaced, not added to.
      discard s.step(f.model.doc, true)
      f.setDecorationLayer(FindDecorationLayer, f.visibleRequests(s))
      f.draw(W, H)
      discard settle()
      ck withClass(host, CurrentFindMatchClass).len == 1
      ck f.onLine(withClass(host, CurrentFindMatchClass)[0], 2)
      ck withClass(host, FindMatchClass).len == reqs.len - 1
      # Cleared: no marks, and the replay's stopped line is still drawn.
      f.setDecorationLayer(FindDecorationLayer, [])
      f.draw(W, H)
      discard settle()
      ck withClass(host, FindMatchClass).len == 0
      ck withClass(host, CurrentFindMatchClass).len == 0
      ck withClass(host, "on-3").len == 1
      # Closed: nothing is requested.
      discard s.accept(f.model.doc)
      ck f.visibleRequests(s).len == 0
    finally:
      closeHeadless()

  test "the find widget, drawn from the session as GPUI draws it":
    var host: ZguiNode
    var r: ZguiRenderer
    openHeadless(float32(W), float32(H), editorCss(), zrNowhere, proc(root: ZguiNode) =
      r = ZguiRenderer()
      host = r.createElement("div")
      r.setAttribute(host, "class", "host")
      r.appendChild(root, host))
    try:
      discard settle()
      var d = initEditingDocument("/src/main.rs", program(5))
      var s: FindVM
      discard s.openFind(d, bkCua, "editor:/src/main.rs", false, fsNone, 1, 0)
      discard s.setQuery(d, "let")
      discard s.toggleWholeWord(d)
      let w = renderFindWidget(r, host, s, d, W)
      discard settle()
      ck w.getAttribute(FindWidgetAttr) == "open"
      ck w.getAttribute("data-ct-find-field") == "let"
      ck w.getAttribute("data-ct-find-count") == "1 of 5"
      ck w.getAttribute("data-ct-find-case") == "off"
      ck w.getAttribute("data-ct-find-word") == "on"
      ck w.getAttribute("data-ct-find-regex") == "off"
      ck w.getAttribute("data-ct-find-in-selection") == "off"
      # One row: the field (its caret drawn), the count, then the four
      # toggles.
      ck w.childCount == 1
      let row = w.nthChild(0)
      ck row.childCount == 6
      var labels: seq[string] = @[]
      for i in 2 ..< 6: labels.add row.nthChild(i).getAttribute("data-ct-find-toggle")
      ck labels == @["Aa", "ab", ".*", "\u2261"]
      # Over the editor's top right.
      let b = borderBox(w)
      ck b.ok and b.x + b.w <= W and b.x >= W - FindWidgetPx - 1
      # The replace row (a writable editor's Ctrl+H; the replay's editor is
      # read-only and never shows it): its field, VS Code's Preserve Case
      # toggle, Replace and All, under the find row.
      s.replaceShown = true
      s.focusField(ffReplace)
      s.setReplace("var")
      s.togglePreserveCase()
      r.removeChild(host, w)
      let wr = renderFindWidget(r, host, s, d, W)
      discard settle()
      ck wr.childCount == 2
      ck wr.getAttribute("data-ct-find-focus") == "replace"
      ck wr.getAttribute("data-ct-replace-field") == "var"
      ck wr.getAttribute("data-ct-preserve-case") == "on"
      let second = wr.nthChild(1)
      var replaceLabels: seq[string] = @[]
      for i in 1 ..< second.childCount:
        replaceLabels.add second.nthChild(i).getAttribute("data-ct-find-toggle")
      ck replaceLabels == @[PreserveCaseLabel, "Replace", "All"]
      s.replaceShown = false
      s.focusField(ffFind)
      r.removeChild(host, wr)
      let w1 = renderFindWidget(r, host, s, d, W)
      discard settle()
      ck w1.childCount == 1
      r.removeChild(host, w1)
      # No match: the count says so.
      discard s.setQuery(d, "zzz")
      let w2 = renderFindWidget(r, host, s, d, W)
      discard settle()
      ck w2.getAttribute("data-ct-find-count") == NoMatchesText
    finally:
      closeHeadless()

  whenEveryTestRan "the suite ran every assertion":
    echo "CHECKS: " & $countedAssertions
    check countedAssertions == ExpectedAssertions
