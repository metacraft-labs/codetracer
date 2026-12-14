## test_zgui_find.nim — the in-document find on the zgui app's editor
## (`app/zgui_find`), driven as the window drives it: each key through the
## editor's key hooks (`zgui_editor_keys`) and the shipped router, over a
## real `ZguiEditorFrame` drawn by zgui's renderer, headless.
##
## The cases hold:
##
##   * CUA: `Ctrl+F` opens the widget over the editor, seeded with the word at
##     the caret, and pushes the find layer; typing searches as it types; the
##     marks are the desktop's `findMatch` / `currentFindMatch` on the drawn
##     lines; `Enter` walks and reveals an off-screen match in the middle of
##     the view; `Escape` closes, keeps the match, pops the layer and clears
##     the marks and the widget;
##   * Vim: `/` opens it empty; `Escape` cancels back to the origin, the view
##     included; `Enter` commits and starts browsing (the router's search
##     mode), which the next key that is not the search's own ends;
##   * the bounded scan: on a document larger than one keystroke's budget,
##     `onFrame` ticks finish the count and stop asking for ticks.
##
## The one stand-in, and why it is not a mock: the window's side of the hooks
## (`gEditorHost`). The test is the window here: it lends the frame, redraws
## it with `draw`, and runs `onFrame` when a tick is requested, as
## `main.buildWindow` does with its timer. The clock is a counter.

import std/[os, strutils, unittest]
import ../../../common/assertion_tally

import isonim_zgui/[bindings, renderer, testing]

import ../app/[zgui_editor_frame, zgui_editor_keys, zgui_find]
import ../../view_vocabulary/[editor_find_classes, editor_frame_model,
                              editor_frame_view, find_widget_view]
import ../../viewmodel/editing_core
import ../../viewmodel/viewmodels/find_vm
import ../../viewmodel/keymap/[context_keys, operation_catalogue]
import ../../viewmodel/keymap/layer_stack
from ../../../common/key_names import kpNative

const Delivery = KeyDelivery(frontEnd: feGpui, platform: hostPlatform(),
                             keyProtocol: kpNative)

var countedAssertions = 0
const ExpectedAssertions = 47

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

proc withAttr(node: ZguiNode; attr: string): seq[ZguiNode] =
  if node.getAttribute(attr).len > 0: result.add node
  for i in 0 ..< node.childCount:
    result.add withAttr(node.nthChild(i), attr)

const MonacoSheet = "third_party/monaco-editor/min/vs/editor/editor.main.css"

proc editorCss(): string =
  let monaco = currentSourcePath().parentDir / "../../../public" / MonacoSheet
  (if fileExists(monaco): readFile(monaco) else: "") & "\n" & editorFrameStylesheet() &
    "\n.host{width:900px;height:400px;position:relative;overflow:hidden}"

proc program(lines: int): string =
  for i in 1 .. lines: result.add "fn f" & $i & "() { let x = " & $i & "; }\n"

const W = 900
const H = 400

type Window = object
  host: ZguiNode
  frame: ZguiEditorFrame
  router: KeymapRouter
  now: int64
  ticks: int
  unrouted: seq[string]

var win: Window

proc redraw() =
  hookBeforeDraw(win.frame)                         # as the editor leaf draws
  win.frame.draw(W, H)
  discard settle()

proc openWindow(base: BaseKeymap; text: string) =
  gZguiFind = ZguiFind()
  openHeadless(float32(W), float32(H), editorCss(), zrNowhere, proc(root: ZguiNode) =
    let r = ZguiRenderer()
    win.host = r.createElement("div")
    r.setAttribute(win.host, "class", "host")
    r.appendChild(root, win.host)
    win.frame = newZguiEditorFrame(r, win.host, dark = true))
  discard settle()
  win.frame.showFile("/src/main.rs", text)
  win.router = initKeymapRouter(base, Delivery)
  win.now = 1_000
  win.ticks = 0
  win.unrouted = @[]
  gEditorHost = ZguiEditorHost(
    frame: proc(): ZguiEditorFrame = win.frame,
    hasFocus: proc(): bool = true,
    redraw: proc() = redraw(),
    tick: proc() = inc win.ticks)
  installZguiFind()
  redraw()

proc key(name: string) =
  ## One key as `main.onWindowKey` routes it.
  win.now += 40
  var path = @[element(ekWindow, "window"), pane("editor"),
               element(ekEditor, "editor", "editor")]
  var navMode = nmNormal
  var facts = SessionFacts(product: pmDebug, replayLoaded: true,
                           editor: editorFactsOf(win.frame.model.doc.state, false))
  hookBeforeRoute(win.router, path, navMode, facts)
  let res = win.router.route(facts, path, navMode, name, win.now)
  if res.kind == erPending: return
  if hookResolved(res, win.now): return
  win.unrouted.add(if res.kind == erOperation: res.operation else: $res.kind)

proc typeKeys(s: string) =
  for ch in s: key($ch)

proc tick() =
  ## The window's timer: one `onFrame` per requested tick.
  let pending = win.ticks
  win.ticks = 0
  for _ in 0 ..< pending:
    win.now += 16
    hookFrame(win.now)

proc findLayers(): int =
  for l in win.router.stack.layers:
    if l.table == FindTable: inc result

proc selected(): tuple[a, b: int] =
  let m = win.frame.model.doc.state.selection.mainRange
  (m.rangeFrom, m.rangeTo)

suite "the in-document find on the zgui app's editor":

  test "CUA: open seeded, type, walk with a reveal, Escape keeps the match":
    openWindow(bkCua, program(200))
    try:
      win.frame.model.doc.moveCaretTo(0, 10)        # on line 1's `let`
      key("Ctrl+f")
      ck gZguiFind.vm.open
      ck gZguiFind.vm.field == "let"
      let widget = withAttr(win.host, FindWidgetAttr)
      ck widget.len == 1
      ck widget[0].getAttribute("data-ct-find-count") == "1 of 200"
      ck withClass(win.host, CurrentFindMatchClass).len == 1
      ck withClass(win.host, FindMatchClass).len >= 5
      # Typing replaces the selected seed and searches as it types.
      typeKeys("x")
      ck findLayers() == 1                           # synced before the key
      ck win.unrouted.len == 0
      checkpoint "unrouted: " & $win.unrouted
      ck gZguiFind.vm.field == "x"
      ck win.frame.model.doc.state.search.pattern == "x"
      ck withAttr(win.host, FindWidgetAttr)[0].getAttribute(
           "data-ct-find-field") == "x"
      # Enter walks; a far match is revealed in the middle of the view.
      for _ in 0 ..< 149: key("Enter")
      checkpoint "unrouted: " & $win.unrouted
      ck gZguiFind.vm.countText(win.frame.model.doc) == "150 of 200"
      ck 150 in win.frame.drawnLines
      ck 1 notin win.frame.drawnLines
      ck withClass(win.host, CurrentFindMatchClass).len == 1
      let kept = selected()
      ck win.frame.model.doc.state.doc[kept.a ..< kept.b] == "x"
      # Escape (CUA's find.close): closed, the match kept, all cleared.
      key("Esc")
      ck not gZguiFind.vm.open
      ck selected() == kept
      key("Right")                                   # the next key syncs the stack
      ck findLayers() == 0
      ck withAttr(win.host, FindWidgetAttr).len == 0
      ck withClass(win.host, FindMatchClass).len == 0
      ck withClass(win.host, CurrentFindMatchClass).len == 0
    finally:
      closeHeadless()

  test "Vim: / opens empty, Escape cancels to the origin, Enter browses":
    openWindow(bkVim, program(200))
    try:
      win.frame.model.doc.moveCaretTo(2, 0)
      let origin = win.frame.model.doc.state.selection
      let top = win.frame.model.scrollTop
      key("/")
      ck gZguiFind.vm.open
      ck gZguiFind.vm.field == ""
      typeKeys("f180")
      ck 180 in win.frame.drawnLines
      key("Esc")                                     # find.cancel
      ck not gZguiFind.vm.open
      ck win.frame.model.doc.state.selection == origin
      ck win.frame.model.scrollTop == top
      key("/")
      typeKeys("f40")
      key("Enter")                                   # find.accept
      ck not gZguiFind.vm.open
      ck gZguiFind.browsing
      let m = selected()
      ck win.frame.model.doc.state.doc[m.a ..< m.a + 4] == "f40("
      key("j")                                       # not the search's own key
      ck not gZguiFind.browsing
    finally:
      closeHeadless()

  test "CUA follows VS Code: no match keeps the last match; Escape on an empty field closes":
    openWindow(bkCua, program(200))
    try:
      win.frame.model.doc.moveCaretTo(4, 0)          # line 5
      let origin = selected()
      key("Ctrl+f")
      key("Backspace")
      typeKeys("f17")
      let onMatch = selected()
      ck onMatch != origin
      typeKeys("zz")                                 # no match now
      ck gZguiFind.vm.countText(win.frame.model.doc) == NoMatchesText
      ck selected() == onMatch
      key("Backspace")
      key("Backspace")                               # `f17` again
      ck selected() == onMatch
      key("Esc")
      ck not gZguiFind.vm.open
      ck selected() == onMatch
      # Reopened and emptied (the last pattern `f17` matches further on), Escape only closes: the selection stays.
      key("Ctrl+f")
      key("Backspace")
      ck gZguiFind.vm.field == ""
      key("Esc")
      ck not gZguiFind.vm.open
      ck selected() == onMatch
    finally:
      closeHeadless()

  test "the bounded scan finishes the count over ticks":
    var text = ""
    for i in 0 ..< 150_000:
      text.add(if i mod 1000 == 999: "let foo = 1;\n" else: "let bar = 2;\n")
    openWindow(bkCua, text)
    try:
      key("Ctrl+f")
      key("Backspace")
      typeKeys("foo")
      ck gZguiFind.vm.scanning
      ck win.ticks > 0
      var rounds = 0
      while win.ticks > 0 and rounds < 200:
        tick()
        inc rounds
      ck not gZguiFind.vm.scanning
      ck win.ticks == 0
      ck gZguiFind.vm.matches.len == 150
      ck withAttr(win.host, FindWidgetAttr)[0].getAttribute(
           "data-ct-find-count").endsWith(" of 150")
    finally:
      closeHeadless()

  whenEveryTestRan "the suite ran every assertion":
    echo "CHECKS: " & $countedAssertions
    check countedAssertions == ExpectedAssertions
