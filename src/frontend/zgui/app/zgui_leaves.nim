## zgui/app/zgui_leaves.nim — the leaves of the zgui front-end: the editor
## pane (drawn through the shared editor's frame, `zgui_editor_frame`), the
## debugger panes through the vocabulary binding, and the dock projection
## drawn as flex containers.
##
## ## WHAT IS SHARED WITH THE GPUI FRONT-END, AND WHAT IS NOT
##
## Shared, imported unchanged, because it is renderer-free:
##   * the shell's leaves (`gpui/app/shell.leavesFor`): which pane is drawn
##     where, with which ViewModel;
##   * the dock projection (`gpui/app/dock_projection.projectDock`): the
##     arrangement as a document of stack and tab panels;
##   * the pane views (`view_vocabulary/pane_views.paneView`) and the editor's
##     surface (`view_vocabulary/editor_surface`), whose rows carry the replay
##     facts the editor's frame draws as the desktop's decorations.
##
## This module's own: turning each of those into zgui elements. Where GPUI
## spells a layout as a style per element, this module writes classes and
## lets one stylesheet (`ZguiLeavesCss`) lay them out — zgui runs CSS.
##
## ## ONLY WHAT CHANGED IS WRITTEN
##
## A pane is drawn once and then updated in place (`zgui_binding.update`); the
## editor's frame rewrites only the lines that changed
## (`editor_frame_view.updateEditorFrame`). So a step writes the editor lines
## whose decorations moved and the cells of the panes that changed. The
## counters (`ZguiLeaves.rowsWritten`, the bindings' `replaced` / `written`)
## let a test hold that to account.

import std/[json, options, strutils, tables]

import isonim_zgui/renderer

import ../../gpui/app/shell
import ../../gpui/app/dock_projection
import ../../gpui/app/pane_names
import ../../view_vocabulary/pane_views
import ../../view_vocabulary/editor_surface
import ../../view_vocabulary/zgui_binding
import ../../../common/view_vocabulary
import ../../../common/value_presentation
import ../../viewmodel/viewmodels/low_level_code_vm
from ../../viewmodel/viewmodels/editor_settings import EditorSettings,
  defaultEditorSettings
import ./zgui_low_level
from ./zgui_editor_frame import ZguiEditorFrame, newZguiEditorFrame, showFile,
  showFacts, revealLine, draw, positionAt, setCaret, setDisplay,
  setDisplayMarks
from ./zgui_editor_keys import hookBeforeDraw
import ../../styles/generated/design_tokens
import ct_docking_layout/layout_model
import headless_app/codetracer_panes

const
  ZguiMedium* = "zgui"
    ## The name this front-end answers to in `EditorSurface.medium`.

  PaneRoleAttribute* = "data-ct-pane"
  StateAttribute* = "data-ct-state"

  DefaultCharPx* = 8.4
    ## The code font's cell before the editor's frame has measured it: the
    ## shared editor's 0.6 em at its 14 px.

proc hex(t: DesignToken): string = DesignTokenHex[t][dmDark]

let ZguiLeavesCss* = """
.ct-window { display: flex; flex-direction: column; width: 100%; height: 100%;
  background-color: """ & hex(dtEditorThemeGround) & """; color: #cccccc;
  font-family: sans-serif; font-size: 13px; }
.ct-body { display: flex; flex-direction: row; flex: 1 1 0; min-height: 0; }
.ct-centre { display: flex; flex: 1 1 0; min-width: 0; min-height: 0; }
.ct-stack { display: flex; flex: 1 1 0; min-width: 0; min-height: 0; }
.ct-stack-row { flex-direction: row; }
.ct-stack-column { flex-direction: column; }
.ct-tabs { display: flex; flex-direction: column; min-width: 0; min-height: 0;
  border: 1px solid #3c3c3c; }
.ct-tabstrip { display: flex; flex-direction: row; flex-shrink: 0;
  background-color: #252526; }
.ct-tab { padding: 1px 10px 3px 10px; border-top: 2px solid transparent;
  color: #9d9d9d; white-space: nowrap; }
.ct-tab-focused { border-top: 2px solid #0078d4; }
.ct-tab-active { color: #ffffff; background-color: """ & hex(dtEditorThemeGround) & """; }
.ct-pane { display: flex; flex-direction: column; flex: 1 1 0; min-height: 0;
  min-width: 0; overflow: hidden; }
.ct-pane-body { flex: 1 1 0; min-height: 0; overflow: hidden; padding: 2px 4px; }
.ct-dock-strip { display: flex; flex-direction: column; flex-shrink: 0;
  background-color: #252526; color: #9d9d9d; padding: 4px 2px; }
.ct-dock-strip-bottom { flex-direction: row; }
.ct-editor-rows { display: flex; flex-direction: column; flex: 1 1 0;
  min-height: 0; overflow: hidden; font-family: monospace; font-size: 13px; }
.ct-report { color: #9d9d9d; padding: 6px; }
"""
  ## The leaves' layout and look. The colours are the design system's dark
  ## editor theme, the tokens the GPUI leaves paint with.

type
  PaneHost* = ref object
    ## One drawn pane: its element, its body and how the body is kept up to
    ## date.
    leaf*: GpuiLeaf
    el*: ZguiNode
    body*: ZguiNode
    binding*: ZguiBinding
      ## the vocabulary pane's binding; nil for the editor and a report.

  EditorHost* = ref object
    el*: ZguiNode
    rowsEl*: ZguiNode
      ## The editor's body: the frame's host.
    rows*: seq[EditorRow]
      ## The surface's rows last shown: the replay facts the frame draws.
    path*: string
    surface*: EditorSurface
      ## The surface last shown, so a caret move redraws from it.
    frame*: ZguiEditorFrame
      ## The shared editor's frame (`zgui_editor_frame`): the whole file the
      ## source service holds, drawn as the desktop's editor draws it.
    frameActive*: bool
      ## The frame shows the current file (false while its text has not
      ## arrived, when the editor's body is empty).
    revealedExec: int
      ## The execution line last revealed in the centre.

  EditorCaret* = object
    ## Where the editor's caret is: a 1-based line and column of the file it
    ## shows, line 0 for no caret. A press on the code puts it there.
    line*, column*: int

  ZguiLeaves* = ref object
    ## Everything this front-end drew for one window.
    renderer*: ZguiRenderer
    root*: ZguiNode
      ## the `.ct-window` element.
    body*: ZguiNode
      ## the dock area, below the top bar.
    panes*: Table[string, PaneHost]
      ## by pane id (`$PaneKind`).
    editor*: EditorHost
    leafSet*: GpuiLeafSet
    rowsWritten*: int
      ## Editor rows created since the counters were last reset.
    onTab*: proc(paneId: string) {.closure.}
      ## A tab's press, for the host to bring that pane to the front.
    onViewKey*: proc(paneId: string; binding: ZguiBinding) {.closure.}
      ## A key a pane's view consumed (a list's highlight, a table's row),
      ## after the view wrote its new state, for the host's timing record.
    editorTab*: ZguiNode
      ## The editor's tab: it names the file the editor shows, as the
      ## desktop's and the GPUI window's editor tabs do.
    editorFile*: string
      ## The base name of the file the editor shows; "" before it has one.
    onRowPress*: proc(paneId: string; row: RowPress) {.closure.}
      ## A pointer press on a row of a pane's list or table, for the host to
      ## do what the press means there (the call trace's row goes to the
      ## call, the event log's to the event).
    caret*: EditorCaret
      ## The editor's caret, drawn on its row as a bar before its column.
    wrapColumns*: int
      ## Soft word wrap (codetracer-pm GUI/Editor-Word-Wrap.md): the code
      ## columns a display row holds while the shown file wraps, 0 when it
      ## does not — set by the host from its `WordWrapState`.
    charPx*: float
      ## The code font's cell, as the editor's frame measured it (0 before
      ## its first draw).
    onEditorPress*: proc(line, column: int) {.closure.}
      ## A press on the editor's code: the line and 1-based column under the
      ## pointer, for the host to put the caret there.
    focusedPane*: string
      ## The pane with the keyboard; its tab, when in front, carries the
      ## focus mark (`.ct-tab-focused`, an accent bar over the tab).
    frontTabs*: Table[string, ZguiNode]
      ## The tab in front of each stack, by pane id.
    lowLevel*: ZguiLowLevel
      ## The Low Level Code pane, when the arrangement shows it.
    lowLevelVM*: LowLevelCodeVM
    onLowLevelPress*: proc() {.closure.}
      ## A press in the Low Level Code pane: the host gives it the keyboard.
    fileText*: proc(path: string): tuple[ok: bool; text: string] {.closure.}
      ## The whole text of a file the source service holds; `ok` false while
      ## it has not arrived. The editor shows the whole document, as the
      ## desktop's does (Viewport-Driven-Loading VDL-AREQ2).
    display*: EditorSettings
      ## The window's editor settings (`viewmodels/editor_settings`), set by
      ## the host: the editor's frame draws with them (`setDisplay`).

  RowPressKind* = enum
    rpOption  ## a list's option, by its `data-option-id`
    rpRow     ## a table's row, by its `data-row-index`

  RowPress* = object
    kind*: RowPressKind
    key*: string

# ---------------------------------------------------------------------------
# The editor
# ---------------------------------------------------------------------------

func structuredValues*(values: openArray[EditorValue]): string =
  ## `name=value|name=value`, in draw order — the GPUI leaves' spelling.
  var parts: seq[string] = @[]
  for v in values: parts.add v.name & "=" & v.value
  parts.join("|")

proc span(r: ZguiRenderer; cls, text: string): ZguiNode =
  result = r.createElement("span")
  if cls.len > 0: r.setAttribute(result, "class", cls)
  r.appendChild(result, r.createTextNode(text))

proc showPath(z: ZguiLeaves; path: string) =
  ## The editor names `path`: its tab, and the stopped line to reveal anew.
  let e = z.editor
  if path == e.path: return
  e.path = path
  e.revealedExec = 0
  let file = path.rsplit({'/', '\\'}, maxsplit = 1)[^1]
  if file.len > 0 and file != z.editorFile:
    z.editorFile = file
    if not z.editorTab.isNil: z.renderer.setTextContent(z.editorTab, file)

proc drawFrame(z: ZguiLeaves; surface: EditorSurface): bool =
  ## The editor drawn through the shared editor's frame, when the source
  ## service holds the file's whole text; false (nothing drawn) otherwise.
  let e = z.editor
  if e.frame.isNil or z.fileText.isNil or surface.path.len == 0: return false
  let ft = z.fileText(surface.path)
  if not ft.ok: return false
  let r = z.renderer
  if not e.frameActive:
    e.frameActive = true
    r.setStyle(e.frame.layers.root, "display", "block")
  z.showPath(surface.path)
  let f = e.frame
  f.setDisplay(z.display)
  f.caretLine = z.caret.line
  f.showFile(surface.path, ft.text)
  f.model.wrapCols = z.wrapColumns
  f.showFacts(surface.rows)
  if z.caret.line > 0: zgui_editor_frame.setCaret(f, z.caret.line, z.caret.column)
  let box = e.rowsEl.borderBox()
  let w = if box.ok and box.w > 0: int(box.w) else: 800
  let h = if box.ok and box.h > 0: int(box.h) else: 600
  if f.executionLine > 0 and f.executionLine != e.revealedExec:
    # The stopped line, revealed in the centre, as the desktop reveals it.
    f.revealLine(f.executionLine, h)
    e.revealedExec = f.executionLine
  f.setDisplayMarks(h)
  hookBeforeDraw(f)
  f.draw(w, h)
  if f.charWidth > 0: z.charPx = f.charWidth
  # Only the lines the draw rewrote (the frame keeps the others' elements).
  z.rowsWritten += f.written
  r.setAttribute(e.el, StateAttribute, "live")
  true

proc updateEditor*(z: ZguiLeaves; surface: EditorSurface) =
  ## Show `surface`'s file through the shared editor's frame, with the
  ## replay facts its rows carry. Until the source service holds the file's
  ## whole text the editor's body stays empty, as the desktop's editor host
  ## does until its source is installed (`ui/editor.pendingEditorHosts`).
  let e = z.editor
  if e.isNil: return
  e.surface = surface
  e.rows = surface.rows
  if z.drawFrame(surface): return
  if e.frameActive:
    # No whole text for this file (yet): the frame hides.
    e.frameActive = false
    if not e.frame.isNil: z.renderer.setStyle(e.frame.layers.root, "display", "none")
  z.showPath(surface.path)
  z.renderer.setAttribute(e.el, StateAttribute,
    if surface.rows.len == 0 and surface.report.len > 0: "editor-report" else: "live")

proc setCaret*(z: ZguiLeaves; line, column: int) =
  ## Put the editor's caret at `line`:`column` (line 0: no caret) and redraw
  ## the rows it left and reached.
  z.caret = EditorCaret(line: max(0, line), column: max(1, column))
  if line <= 0: z.caret = EditorCaret()
  if not z.editor.isNil: z.updateEditor(z.editor.surface)

proc editorPressAt*(z: ZguiLeaves; ev: ZguiEvent): bool =
  ## A press on the editor's text: the caret goes to the line and column
  ## under the pointer, read off the frame's spans (`positionAt`).
  if z.editor.isNil or not z.editor.frameActive: return false
  let at = z.editor.frame.positionAt(ev.x, ev.y)
  if at.line <= 0: return false
  if not z.onEditorPress.isNil: z.onEditorPress(at.line, at.column)
  true

proc titleOf(leaf: GpuiLeaf): string =
  if leaf.title.len > 0: leaf.title
  elif leaf.kind == glkBuiltin: gpuiPaneName(leaf.builtin)
  else: leaf.paneId

proc paneModel(leaf: GpuiLeaf): (ViewNode, string) =
  ## The pane's vocabulary tree, or the report it shows instead.
  if leaf.kind != glkBuiltin:
    return (nil, "This pane is provided by an extension that is not loaded: " &
                 leaf.paneId)
  if not leaf.live and leaf.builtin notin PaneAcceptedExceptions:
    # The session supplies the debugger panes' ViewModels; a pane whose
    # ViewModel a host attaches (VCS, tests, build) has none in this
    # proof of concept, and says so rather than promising one.
    return (nil, titleOf(leaf) & " — not available in the zgui front-end yet")
  let pv = paneView(leaf.builtin, leaf.vm, GpuiPanelBudget, ZguiMedium)
  (pv.root, pv.report)

proc rowPressAt*(r: ZguiRenderer; target, stop: ZguiNode): Option[RowPress] =
  ## The list option or table row an element pressed at `target` belongs to,
  ## looking no higher than `stop`.
  var n = target
  var guard = 0
  while not n.isNil and n.handle != stop.handle and guard < 32:
    let option = getAttribute(n, "data-option-id")
    if option.len > 0: return some(RowPress(kind: rpOption, key: option))
    let row = getAttribute(n, "data-row-index")
    if row.len > 0: return some(RowPress(kind: rpRow, key: row))
    n = r.parentNode(n)
    inc guard
  none(RowPress)

# The closures a pane installs are made by these procs rather than inline in
# `renderPane`. Inline, Nim 2.2.4 (ORC) moved `renderPane`'s shared closure
# environment into the binding's `onKeyHandled` -- its early-`return` branches
# make closures too -- and the next statement read through a nil environment:
# the window died building its first pane (codetracer-pm
# issues/2026-12-05-zgui-front-end-segfaults-building-the-file-tree-pane-on-agents.md).
# Each of these owns its own environment, so `renderPane` captures nothing.

proc editorPress(z: ZguiLeaves): ZguiHandler =
  result = proc(ev: ZguiEvent): uint32 =
    if z.editorPressAt(ev): 1'u32 else: 0'u32

proc lowLevelPress(z: ZguiLeaves): proc() =
  result = proc() =
    if not z.onLowLevelPress.isNil: z.onLowLevelPress()

proc keyHandled(z: ZguiLeaves; paneId: string;
                binding: ZguiBinding): proc(id: string) =
  result = proc(id: string) =
    if not z.onViewKey.isNil: z.onViewKey(paneId, binding)

proc rowPress(z: ZguiLeaves; paneId: string; body: ZguiNode): ZguiHandler =
  ## A press on a row: the body's listener, since the binding rewrites the
  ## rows inside it in place. The row is the nearest element above the
  ## pressed one that names an option or a table row.
  let r = z.renderer
  result = proc(ev: ZguiEvent): uint32 =
    if z.onRowPress.isNil: return 0
    let press = rowPressAt(r, ev.target, body)
    if press.isNone: return 0
    z.onRowPress(paneId, press.get)
    3

proc renderPane(z: ZguiLeaves; leaf: GpuiLeaf): PaneHost =
  let r = z.renderer
  result = PaneHost(leaf: leaf)
  result.el = r.createElement("div")
  r.setAttribute(result.el, "class", "ct-pane")
  r.setAttribute(result.el, PaneRoleAttribute, leaf.paneId)
  result.body = r.createElement("div")
  r.setAttribute(result.body, "class",
    if leaf.kind == glkBuiltin and leaf.builtin == paneEditor:
      "ct-editor-rows" else: "ct-pane-body")
  r.appendChild(result.el, result.body)
  if leaf.kind == glkBuiltin and leaf.builtin == paneEditor:
    z.editor = EditorHost(el: result.el, rowsEl: result.body,
                          frame: newZguiEditorFrame(r, result.body, dark = true))
    # The frame's layers are placed absolutely in the body, as the shared
    # editor's are in its host; hidden until it shows a file.
    r.setStyle(result.body, "position", "relative")
    r.setStyle(z.editor.frame.layers.root, "display", "none")
    r.setAttribute(result.el, StateAttribute, "live")
    addListener(result.body, "click", z.editorPress())
    return
  if leaf.kind == glkBuiltin and leaf.builtin == paneLowLevelCode and leaf.live:
    # The listing is this front-end's own drawing of the shared ViewModel
    # (`zgui_low_level`): its header and rows carry what a reader reads.
    let vm = LowLevelCodeVM(leaf.vm)
    z.lowLevelVM = vm
    z.lowLevel = renderLowLevel(r, vm)
    z.lowLevel.onPress = z.lowLevelPress()
    r.setAttribute(result.body, "class", "ct-pane-body ct-ll-body")
    r.appendChild(result.body, z.lowLevel.el)
    r.setAttribute(result.el, StateAttribute, "live")
    return
  let (model, report) = paneModel(leaf)
  if model.isNil:
    r.setAttribute(result.el, StateAttribute, "pane-report")
    r.appendChild(result.body, span(r, "ct-report", report))
    return
  r.setAttribute(result.el, StateAttribute,
                 if report.len > 0: "pane-report" else: "live")
  result.binding = renderZgui(r, model)
  result.binding.onKeyHandled = z.keyHandled(leaf.paneId, result.binding)
  r.appendChild(result.body, result.binding.root)
  addListener(result.body, "click", z.rowPress(leaf.paneId, result.body))

proc refreshPane*(z: ZguiLeaves; paneId: string) =
  ## Bring one pane up to date with its ViewModel, in place.
  let host = z.panes.getOrDefault(paneId)
  if host.isNil or host.binding.isNil: return
  let (model, report) = paneModel(host.leaf)
  if model.isNil: return
  host.binding.update(model)
  z.renderer.setAttribute(host.el, StateAttribute,
                          if report.len > 0: "pane-report" else: "live")

proc setFocusedPane*(z: ZguiLeaves; paneId: string) =
  ## Move the focus mark to `paneId`'s tab (when it is in front).
  let r = z.renderer
  for id, tab in z.frontTabs:
    r.setAttribute(tab, "class", if id == paneId: "ct-tab ct-tab-active ct-tab-focused"
                                 else: "ct-tab ct-tab-active")
  z.focusedPane = paneId

proc refreshLowLevel*(z: ZguiLeaves) =
  ## The Low Level Code pane, drawn again from its ViewModel.
  if z.lowLevel.isNil: return
  z.lowLevel.update(z.lowLevelVM, z.lowLevel.rowCapacity())

proc refreshPanes*(z: ZguiLeaves) =
  for id, host in z.panes:
    if not host.binding.isNil: z.refreshPane(id)
  z.refreshLowLevel()

proc resetCounters*(z: ZguiLeaves) =
  z.rowsWritten = 0
  for _, host in z.panes:
    if not host.binding.isNil: host.binding.resetCounters()

proc paneWork*(z: ZguiLeaves): tuple[replaced, written: int] =
  for _, host in z.panes:
    if not host.binding.isNil:
      result.replaced += host.binding.replaced
      result.written += host.binding.written

# ---------------------------------------------------------------------------
# The dock projection, as flex containers
# ---------------------------------------------------------------------------

proc paneIdOf(panel: JsonNode): string =
  let info = panel{"info", "panel"}
  if info.isNil: return panel{"panel_name"}.getStr("")
  if info.hasKey(PaneInfoKey): info[PaneInfoKey].getStr("")
  else: info{ContributedPaneInfoKey}.getStr("")

proc leafFor(z: ZguiLeaves; paneId: string): (bool, GpuiLeaf) =
  for leaf in z.leafSet.leaves:
    if leaf.paneId == paneId and not leaf.topStrip: return (true, leaf)
  (false, GpuiLeaf())

proc paneElement(z: ZguiLeaves; paneId: string): ZguiNode =
  let (ok, leaf) = z.leafFor(paneId)
  if not ok: return span(z.renderer, "ct-report", paneId)
  let host = z.renderPane(leaf)
  z.panes[paneId] = host
  host.el

proc renderPanel(z: ZguiLeaves; panel: JsonNode): ZguiNode

proc onTabClick(z: ZguiLeaves; id: string): ZguiHandler =
  ## Made outside the loop that installs it, so each tab answers for itself.
  result = proc(ev: ZguiEvent): uint32 =
    if not z.onTab.isNil: z.onTab(id)
    0'u32

proc renderTabs(z: ZguiLeaves; panel: JsonNode): ZguiNode =
  let r = z.renderer
  result = r.createElement("div")
  r.setAttribute(result, "class", "ct-tabs")
  let kids = panel{"children"}.getElems
  let active = clamp(panel{"info", "tabs", "active_index"}.getInt(0), 0,
                     max(0, kids.len - 1))
  let strip = r.createElement("div")
  r.setAttribute(strip, "class", "ct-tabstrip")
  for i, k in kids:
    let id = paneIdOf(k)
    let (ok, leaf) = z.leafFor(id)
    let title =
      if id == $paneEditor and z.editorFile.len > 0: z.editorFile
      elif ok: titleOf(leaf)
      else: id
    let focused = i == active and id == z.focusedPane
    let tab = span(r, if i == active: (if focused: "ct-tab ct-tab-active ct-tab-focused"
                                       else: "ct-tab ct-tab-active")
                      else: "ct-tab",
                   title)
    r.setAttribute(tab, "data-ct-tab", id)
    if i == active: z.frontTabs[id] = tab
    if id == $paneEditor: z.editorTab = tab
    addListener(tab, "click", z.onTabClick(id))
    r.appendChild(strip, tab)
  r.appendChild(result, strip)
  if kids.len > 0:
    r.appendChild(result, z.paneElement(paneIdOf(kids[active])))

proc renderPanel(z: ZguiLeaves; panel: JsonNode): ZguiNode =
  let r = z.renderer
  case panel{"panel_name"}.getStr("")
  of "StackPanel":
    result = r.createElement("div")
    let axis = panel{"info", "stack", "axis"}.getInt(0)
    r.setAttribute(result, "class",
      "ct-stack " & (if axis == 0: "ct-stack-row" else: "ct-stack-column"))
    let sizes = panel{"info", "stack", "sizes"}.getElems
    for i, c in panel{"children"}.getElems:
      let child = z.renderPanel(c)
      # The projected extents become flex weights, so the arrangement keeps
      # its proportions at whatever size the window is.
      let grow = if i < sizes.len: max(1.0, sizes[i].getFloat) else: 1.0
      r.setStyle(child, "flex", $grow & " 1 0px")
      r.setStyle(child, "min-width", "0")
      r.setStyle(child, "min-height", "0")
      r.appendChild(result, child)
  of "TabPanel":
    result = z.renderTabs(panel)
  else:
    result = z.paneElement(paneIdOf(panel))

proc renderDockStrip(z: ZguiLeaves; dock: JsonNode; bottom: bool): ZguiNode =
  ## A docked edge, drawn closed as the projection says (`open: false`): a
  ## strip naming its panes.
  let r = z.renderer
  result = r.createElement("div")
  r.setAttribute(result, "class",
    if bottom: "ct-dock-strip ct-dock-strip-bottom" else: "ct-dock-strip")
  r.setAttribute(result, "data-ct-dock-placement", dock{"placement"}.getStr(""))
  for k in dock{"panel", "children"}.getElems:
    let id = paneIdOf(k)
    let (ok, leaf) = z.leafFor(id)
    r.appendChild(result, span(r, "ct-tab", if ok: titleOf(leaf) else: id))

proc renderLeaves*(r: ZguiRenderer; leafSet: GpuiLeafSet;
                   projection: DockProjection; topBar: ZguiNode): ZguiLeaves =
  ## The window's whole tree: the top bar, then the projected arrangement.
  result = ZguiLeaves(renderer: r, leafSet: leafSet, focusedPane: $paneEditor,
                      display: defaultEditorSettings())
  result.root = r.createElement("div")
  r.setAttribute(result.root, "class", "ct-window")
  r.setAttribute(result.root, "data-ct-window", $int(leafSet.windowId))
  if not topBar.isNil: r.appendChild(result.root, topBar)
  if projection.status == dpsRefused or leafSet.refused.len > 0:
    r.setAttribute(result.root, StateAttribute, "refused")
    r.appendChild(result.root, span(r, "ct-report",
      "layout refused: " & describe(leafSet.refused)))
    return
  let doc = projection.state
  let body = r.createElement("div")
  r.setAttribute(body, "class", "ct-body")
  result.body = body
  if doc.hasKey("left_dock"):
    r.appendChild(body, result.renderDockStrip(doc["left_dock"], false))
  let centre = r.createElement("div")
  r.setAttribute(centre, "class", "ct-centre")
  r.appendChild(centre, result.renderPanel(doc["center"]))
  r.appendChild(body, centre)
  if doc.hasKey("right_dock"):
    r.appendChild(body, result.renderDockStrip(doc["right_dock"], false))
  r.appendChild(result.root, body)
  if doc.hasKey("bottom_dock"):
    r.appendChild(result.root, result.renderDockStrip(doc["bottom_dock"], true))

proc rebuildArrangement*(z: ZguiLeaves; leafSet: GpuiLeafSet;
                         projection: DockProjection) =
  ## The arrangement changed (a tab was brought to the front): draw it again.
  ## The panes are drawn again with it; their ViewModels are unchanged.
  let r = z.renderer
  z.leafSet = leafSet
  z.panes = initTable[string, PaneHost]()
  z.frontTabs = initTable[string, ZguiNode]()
  z.lowLevel = nil
  z.lowLevelVM = nil
  let oldEditor = z.editor
  z.editor = nil
  if projection.status == dpsRefused: return
  let centre = r.createElement("div")
  r.setAttribute(centre, "class", "ct-centre")
  r.appendChild(centre, z.renderPanel(projection.state["center"]))
  var old = r.firstChild(z.body)
  while not old.isNil:
    if getAttribute(old, "class") == "ct-centre": break
    old = r.nextSibling(old)
  if not old.isNil:
    r.insertBefore(z.body, centre, old)
    old.release()
  discard oldEditor
