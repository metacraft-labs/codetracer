## test_zgui_window_build.nim — the zgui window's panes are built, and what
## each pane hands back afterwards still reaches its pane.
##
## `zgui_leaves.renderPane` builds a pane's element and installs the closures
## that answer for it later: the binding's `onKeyHandled`, the body's row
## press, the editor's press and the Low Level Code listing's press. Nim 2.2.4
## under ORC compiled the pane path with an early-`return` branch that makes a
## closure, then `onKeyHandled`, then a later closure, so that the shared
## closure environment was moved into `onKeyHandled` and the next statement
## read through a nil one. `codetracer-zgui` died with SIGSEGV building its
## first pane (the File Tree), before a window opened (codetracer-pm
## issues/2026-12-05-zgui-front-end-segfaults-building-the-file-tree-pane-on-agents.md).
## These cases build the window through the shipped `renderLeaves` and use
## each closure afterwards.
##
## Run (needs the isonim-zgui shim on the library path, as `just test-zgui`
## puts it):
##   nim c -r --path:src/frontend/viewmodel src/frontend/zgui/tests/test_zgui_window_build.nim
##
## No mocks of the code under test: the shipped leaves and binding, a real
## ViewModel over the stories' store, and zgui's own headless document and
## pointer dispatch.

import std/[json, strutils, tables, unittest]
import ../../../common/assertion_tally

import isonim_zgui/[renderer, testing]

import ct_docking_layout/layout_model
import headless_app/codetracer_panes
import ../../gpui/app/shell
import ../../gpui/app/dock_projection
import ../../view_vocabulary/[editor_surface, zgui_binding]
import ../../stories/story_fixtures
import ../../viewmodel/viewmodels/filesystem_vm
import ../app/[zgui_editor_frame, zgui_leaves]

var countedAssertions = 0
const ExpectedAssertions = 15

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const FileTreeId = "fileTree"

proc oneLeafWindow(r: ZguiRenderer; leaf: GpuiLeaf): ZguiLeaves =
  ## The window `renderLeaves` builds when the projection's centre is the one
  ## pane `leaf` draws.
  let projection = DockProjection(status: dpsProjected,
                                  state: %*{"center": {"panel_name": leaf.paneId}})
  renderLeaves(r, GpuiLeafSet(leaves: @[leaf]), projection, noNode)

suite "a pane drawn through the vocabulary binding":
  test "the File Tree pane is built, and its key and row closures reach it":
    var root: ZguiNode
    openHeadless(900, 600, ZguiVocabularyCss & ZguiLeavesCss, zrNowhere,
                 proc(n: ZguiNode) = root = n)
    try:
      let r = ZguiRenderer()
      let vm = createFilesystemVM(makeStore())
      vm.applyFilesystem()
      let z = r.oneLeafWindow(GpuiLeaf(kind: glkBuiltin, paneId: FileTreeId,
                                       builtin: paneFileTree, title: "Files",
                                       vm: vm))
      root.mount(z.root)
      discard settle()
      ck z.panes.hasKey(FileTreeId)
      let host = z.panes[FileTreeId]
      ck not host.binding.isNil
      ck getAttribute(host.el, StateAttribute) == "live"
      ck r.parentNode(host.binding.root).handle == host.body.handle
      # The binding's key hook names this pane and this binding.
      var keyed: tuple[paneId: string, binding: ZguiBinding]
      z.onViewKey = proc(paneId: string; binding: ZguiBinding) =
        keyed = (paneId, binding)
      host.binding.onKeyHandled("any")
      ck keyed.paneId == FileTreeId
      ck keyed.binding == host.binding
      # A press in the pane runs the body's row-press closure: it reads the
      # renderer, the body and the pane id it captured. A File Tree item is
      # neither a list option nor a table row, so no row is reported.
      var pressed = 0
      z.onRowPress = proc(paneId: string; row: RowPress) = inc pressed
      host.body.fireEvent("click")
      ck pressed == 0
    finally:
      closeHeadless()

suite "the editor pane":
  test "the editor pane is built and a press on it reaches the editor":
    var root: ZguiNode
    openHeadless(900, 400, ZguiLeavesCss, zrNowhere, proc(n: ZguiNode) = root = n)
    try:
      let r = ZguiRenderer()
      let z = r.oneLeafWindow(GpuiLeaf(kind: glkBuiltin, paneId: $paneEditor,
                                       builtin: paneEditor, title: "Editor"))
      root.mount(z.root)
      discard settle()
      ck not z.editor.isNil
      ck getAttribute(z.panes[$paneEditor].el, StateAttribute) == "live"
      var pressed = false
      z.onEditorPress = proc(line, column: int) = pressed = true
      let surface = editorSurfaceForProject("main.py", "x = 1\n", ZguiMedium,
                                            false, viewportTop = 1,
                                            viewportHeight = 10)
      # Before the source service holds the file's text the editor's body is
      # empty, as the desktop's editor host is until its source arrives: no
      # other drawing of the file stands in, and a press reaches no line.
      var held = false
      z.fileText = proc(path: string): tuple[ok: bool; text: string] =
        (held, if held: "x = 1\n" else: "")
      z.updateEditor(surface)
      discard settle()
      ck not z.editor.frameActive
      ck textContent(z.editor.rowsEl).strip.len == 0
      z.editor.rowsEl.fireEvent("click")
      ck not pressed
      # The text arrives: the frame draws the file, and a press on its line
      # reaches the editor.
      held = true
      z.updateEditor(surface)
      discard settle()
      ck z.editor.frameActive
      let line = z.editor.frame.lineElementsOf(1)
      ck line.len == 1
      if line.len == 1: line[0].fireEvent("click")
      ck pressed
    finally:
      closeHeadless()

whenEveryTestRan "the declared count was reached":
  check countedAssertions == ExpectedAssertions
