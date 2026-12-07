## zgui/app/zgui_leaves.nim — the leaves of the zgui front-end: the editor's
## rows, the debugger panes through the vocabulary binding, and the dock
## projection drawn as flex containers.
##
## ## WHAT IS SHARED WITH THE GPUI FRONT-END, AND WHAT IS NOT
##
## Shared, imported unchanged, because it is renderer-free:
##   * the shell's leaves (`gpui/app/shell.leavesFor`): which pane is drawn
##     where, with which ViewModel;
##   * the dock projection (`gpui/app/dock_projection.projectDock`): the
##     arrangement as a document of stack and tab panels;
##   * the pane views (`view_vocabulary/pane_views.paneView`) and the editor's
##     row model (`view_vocabulary/editor_surface`), with its per-line flow
##     state and inline values.
##
## This module's own: turning each of those into zgui elements. Where GPUI
## spells a layout as a style per element, this module writes classes and
## lets one stylesheet (`ZguiLeavesCss`) lay them out — zgui runs CSS.
##
## ## ONLY WHAT CHANGED IS WRITTEN
##
## A pane is drawn once and then updated in place (`zgui_binding.update`); an
## editor row is replaced only when the row model says something different
## about it. So a step writes the rows whose pointer, values or flow moved and
## the cells of the panes that changed. The counters (`ZguiLeaves.rowsWritten`,
## the bindings' `replaced` / `written`) let a test hold that to account.

import std/[json, math, options, strutils, tables]
from std/unicode import runes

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
import ./zgui_low_level
from ./zgui_editor_frame import ZguiEditorFrame, newZguiEditorFrame, showFile,
  showFacts, revealLine, draw, positionAt, setCaret
from ./zgui_editor_keys import hookBeforeDraw
import ../../tui/app/syntax/lexical
import ../../tui/app/theme/editor_theme
import ../../styles/generated/design_tokens
import ct_docking_layout/layout_model
import headless_app/codetracer_panes
from codetracer_embed import wrapRowsOf, ColumnPolicy, ViewColumnPolicy
from isonim_tui/text/width import awNarrow

const
  ZguiMedium* = "zgui"
    ## The name this front-end answers to in `EditorSurface.medium`.

  PaneRoleAttribute* = "data-ct-pane"
  StateAttribute* = "data-ct-state"
  EditorRowAttribute* = "data-ct-row"
  EditorPointerAttribute* = "data-ct-pointer"
  EditorMarkAttribute* = "data-ct-mark"
  EditorFlowAttribute* = "data-ct-flow"
  EditorHeldAttribute* = "data-ct-held"
  EditorValuesAttribute* = "data-ct-values"
  InlineValuesAttribute* = "data-ct-inline-values"
    ## The attribute names the GPUI leaves write, spelled the same, so a reader
    ## of either front-end's tree asks the same question.

  EditorLinePx* = 20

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
.ct-row { display: flex; flex-direction: row; flex-shrink: 0; height: """ &
  $EditorLinePx & """px; line-height: """ & $EditorLinePx & """px;
  white-space: nowrap; overflow: hidden; }
.ct-gutter { display: flex; flex-direction: row; flex-shrink: 0; width: 64px;
  color: """ & hex(dtEditorThemeLineNumber) & """; }
.ct-ptr { width: 14px; flex-shrink: 0; color: #ffcc00; }
.ct-mark { width: 14px; flex-shrink: 0; color: #e51400; }
.ct-num { flex: 1 1 0; text-align: right; padding-right: 8px; }
.ct-code { display: block; position: relative; flex: 1 1 0; min-width: 0;
  white-space: pre; overflow: hidden; }
.ct-caret { position: absolute; top: 1px; width: 2px; height: 18px;
  background-color: #aeafad; }
.ct-row-exec .ct-code { background-color: """ & hex(dtEditorThemeExecutionLine) & """; }
.ct-row-exec .ct-num { color: """ & hex(dtEditorThemeActiveLineNumber) & """; }
.ct-row-skip .ct-code { opacity: 0.5; }
.ct-flow { display: inline-block; padding-left: 18px; font-family: sans-serif;
  font-size: 12px; }
.ct-chip { display: inline-block; margin-right: 7px; padding: 0 7px; height: 18px;
  line-height: 18px; margin-top: 1px; border-radius: 4px;
  background-color: #3a3d41; white-space: nowrap; }
.ct-chip-name { color: #9d9d9d; padding-right: 7px; }
.ct-chip-value { color: #e8e8e8; font-weight: bold; }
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
    rows*: seq[EditorRow]
    rowEls*: seq[ZguiNode]
    carets*: seq[int]
      ## The caret's column drawn in each row, 0 for none.
    parts*: seq[tuple[part, parts, startCol: int]]
      ## Soft wrap: which display row of its line each drawn row is (0 of 1
      ## for a line that does not wrap) and the line's column it starts at.
    wrapColumns*: int
      ## The columns the rows were wrapped at (0: no wrap).
    path*: string
    surface*: EditorSurface
      ## The surface last shown, so a caret move redraws from it.
    frame*: ZguiEditorFrame
      ## The shared editor's frame (`zgui_editor_frame`): the whole file the
      ## source service holds, drawn as the desktop's editor draws it. The
      ## rows above stay for a file whose text has not arrived.
    frameActive*: bool
      ## The frame shows the current file (false: the rows do).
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
      ## The code font's advance, measured off a drawn row (0 before one).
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

  RowPressKind* = enum
    rpOption  ## a list's option, by its `data-option-id`
    rpRow     ## a table's row, by its `data-row-index`

  RowPress* = object
    kind*: RowPressKind
    key*: string

# ---------------------------------------------------------------------------
# The editor
# ---------------------------------------------------------------------------

func markGlyph(m: EditorMark): string =
  case m
  of emNone: ""
  of emBreakpoint: "●"
  of emTracepoint: "◆"
  else: "○"

func structuredValues*(values: openArray[EditorValue]): string =
  ## `name=value|name=value`, in draw order — the GPUI leaves' spelling.
  var parts: seq[string] = @[]
  for v in values: parts.add v.name & "=" & v.value
  parts.join("|")

func inlineValueText*(values: openArray[EditorValue]): string =
  ## `/* x: 42, str: "ready" */`, or "" for no values.
  if values.len == 0: return ""
  var parts: seq[string] = @[]
  for v in values: parts.add v.name & ": " & v.value
  "/* " & parts.join(", ") & " */"

func sameRow(a, b: EditorRow): bool =
  a.line == b.line and a.text == b.text and a.held == b.held and
    a.pointer == b.pointer and a.mark == b.mark and a.flow == b.flow and
    a.values == b.values

proc span(r: ZguiRenderer; cls, text: string): ZguiNode =
  result = r.createElement("span")
  if cls.len > 0: r.setAttribute(result, "class", cls)
  r.appendChild(result, r.createTextNode(text))

const DefaultCharPx* = 7.8
  ## The code font's advance before a row has been measured.

proc renderEditorRow*(r: ZguiRenderer; row: EditorRow;
                      runs: seq[TokenRun]; caretColumn = 0;
                      charPx = DefaultCharPx;
                      part = 0; parts = 1; startCol = 0): ZguiNode =
  ## One row of the source editor. Every attribute is the row model's own
  ## field stringified; the look is the stylesheet's, chosen by class.
  result = r.createElement("div")
  var cls = "ct-row"
  if row.pointer == eptExecution: cls.add " ct-row-exec"
  if row.flow == efsNotTaken: cls.add " ct-row-skip"
  r.setAttribute(result, "class", cls)
  r.setAttribute(result, EditorRowAttribute, $row.line)
  r.setAttribute(result, EditorPointerAttribute, $row.pointer)
  r.setAttribute(result, EditorMarkAttribute, $row.mark)
  r.setAttribute(result, EditorFlowAttribute, $row.flow)
  r.setAttribute(result, EditorHeldAttribute, $row.held)
  r.setAttribute(result, EditorValuesAttribute, structuredValues(row.values))
  if parts > 1:
    # A display row of a wrapped line: `<row>/<rows>`, and the line's column
    # its text starts at (the press reads it back).
    r.setAttribute(result, "data-ct-wrap-row", $part & "/" & $parts)
    r.setAttribute(result, "data-ct-wrap-start", $startCol)
    if part < parts - 1:
      # A continued row's last column: a press past its text lands before
      # its last character's end, not on the next row's first.
      var cols = 0
      for _ in row.text.runes: inc cols
      r.setAttribute(result, "data-ct-wrap-end", $(startCol + cols))

  let gutter = r.createElement("div")
  r.setAttribute(gutter, "class", "ct-gutter")
  # The pointer, the mark and the number are the line's FIRST row's; a
  # continuation row's gutter is blank, its cells kept so the code lines up.
  let first = part == 0
  r.appendChild(gutter, span(r, "ct-ptr",
    if first and row.pointer == eptExecution: "▶" else: " "))
  r.appendChild(gutter, span(r, "ct-mark",
                             if first: markGlyph(row.mark) else: ""))
  r.appendChild(gutter, span(r, "ct-num", if first: $row.line else: ""))
  r.appendChild(result, gutter)

  let code = r.createElement("div")
  r.setAttribute(code, "class", "ct-code")
  if not row.held:
    r.appendChild(code, span(r, "", "…"))
  elif runs.len == 0:
    r.appendChild(code, span(r, "", row.text))
  else:
    for run in runs:
      let s = span(r, "", run.text)
      r.setStyle(s, "color", DesignTokenHex[tokenClassToken(run.class)][dmDark])
      r.appendChild(code, s)

  # The flow's inline values, as the desktop draws them: one chip per value
  # after the code, the name subdued and the value bold.
  if row.values.len > 0:
    let flow = r.createElement("div")
    r.setAttribute(flow, "class", "ct-flow")
    r.setAttribute(flow, InlineValuesAttribute, inlineValueText(row.values))
    for v in row.values:
      let chip = r.createElement("div")
      r.setAttribute(chip, "class", "ct-chip")
      r.appendChild(chip, span(r, "ct-chip-name", v.name))
      r.appendChild(chip, span(r, "ct-chip-value", v.value))
      r.appendChild(flow, chip)
    r.appendChild(code, flow)
  if caretColumn > 0:
    let caret = r.createElement("div")
    r.setAttribute(caret, "class", "ct-caret")
    r.setAttribute(caret, "data-ct-caret", $caretColumn)
    r.setStyle(caret, "left", $int(float(caretColumn - 1) * charPx) & "px")
    r.appendChild(code, caret)
  r.appendChild(result, code)

proc editorRunsOf*(surface: EditorSurface): seq[seq[TokenRun]] =
  ## Every row's text classified as the terminal and GPUI classify it.
  let lexer = lineLexerForPath(surface.path)
  var context = if surface.entryContext.len > 0: surface.entryContext
                else: initialContext(lexer)
  for row in surface.rows:
    if lexer == lxNone or not row.held: result.add @[]
    else: result.add tokenRuns(lexer, row.text, context)

const ZguiWrapPolicy = ViewColumnPolicy

func slicedRuns(runs: seq[TokenRun]; a, b: int): seq[TokenRun] =
  ## The runs of a line cut to its bytes `[a, b)`.
  var at = 0
  for run in runs:
    let s = max(a, at)
    let t = min(b, at + run.text.len)
    if t > s: result.add TokenRun(text: run.text[s - at ..< t - at], class: run.class)
    at += run.text.len

proc wrappedSurface*(surface: EditorSurface; cols: int):
    tuple[rows: seq[EditorRow]; runs: seq[seq[TokenRun]];
          parts: seq[tuple[part, parts, startCol: int]]] =
  ## The rows the editor draws: each surface row whole when nothing wraps,
  ## else one per display row (`word_wrap_setting.wrapRowsOf`), its text the
  ## piece's bytes and the inline values on the line's last row.
  let runs = editorRunsOf(surface)
  for i, row in surface.rows:
    if cols <= 0 or not row.held:
      result.rows.add row
      result.runs.add runs[i]
      result.parts.add (0, 1, 0)
      continue
    let pieces = wrapRowsOf(row.text, cols, ZguiWrapPolicy, row.line - 1)
    for k, p in pieces:
      var piece = row
      piece.text = row.text[p.startByte ..< p.endByte]
      if k < pieces.len - 1: piece.values = @[]
      result.rows.add piece
      result.runs.add slicedRuns(runs[i], p.startByte, p.endByte)
      var startCol = 0
      for _ in row.text[0 ..< p.startByte].runes: inc startCol
      result.parts.add (k, pieces.len, startCol)

proc drawFrame(z: ZguiLeaves; surface: EditorSurface): bool =
  ## The editor drawn through the shared editor's frame, when the source
  ## service holds the file's whole text; false (nothing drawn) otherwise.
  let e = z.editor
  if e.frame.isNil or z.fileText.isNil or surface.path.len == 0: return false
  let ft = z.fileText(surface.path)
  if not ft.ok: return false
  let r = z.renderer
  if not e.frameActive:
    # The rows' elements give way to the frame's.
    for el in e.rowEls: el.release()
    e.rowEls = @[]
    e.rows = @[]
    e.carets = @[]
    e.parts = @[]
    e.frameActive = true
    r.setStyle(e.frame.layers.root, "display", "block")
  if surface.path != e.path:
    e.path = surface.path
    e.revealedExec = 0
    let file = surface.path.rsplit({'/', '\\'}, maxsplit = 1)[^1]
    if file.len > 0 and file != z.editorFile:
      z.editorFile = file
      if not z.editorTab.isNil: r.setTextContent(z.editorTab, file)
  let f = e.frame
  f.showFile(surface.path, ft.text)
  f.model.wrapCols = z.wrapColumns
  e.rows = surface.rows
  f.showFacts(surface.rows)
  if z.caret.line > 0: zgui_editor_frame.setCaret(f, z.caret.line, z.caret.column)
  let box = e.rowsEl.borderBox()
  let w = if box.ok and box.w > 0: int(box.w) else: 800
  let h = if box.ok and box.h > 0: int(box.h) else: 600
  if f.executionLine > 0 and f.executionLine != e.revealedExec:
    # The stopped line, revealed in the centre, as the desktop reveals it.
    f.revealLine(f.executionLine, h)
    e.revealedExec = f.executionLine
  hookBeforeDraw(f)
  f.draw(w, h)
  # Only the lines the draw rewrote (the frame keeps the others' elements).
  z.rowsWritten += f.written
  r.setAttribute(e.el, StateAttribute, "live")
  true

proc updateEditor*(z: ZguiLeaves; surface: EditorSurface) =
  ## Show `surface`'s rows, creating only the rows that differ from what is
  ## drawn.
  let e = z.editor
  if e.isNil: return
  let r = z.renderer
  e.surface = surface
  if z.drawFrame(surface): return
  if e.frameActive:
    # No whole text for this file (yet): the rows draw it, the frame hides.
    e.frameActive = false
    e.path = ""
    if not e.frame.isNil: r.setStyle(e.frame.layers.root, "display", "none")
  let wrapped = wrappedSurface(surface, z.wrapColumns)
  let runs = wrapped.runs
  if surface.path != e.path:
    # Another file: no row of the old one says anything about the new one.
    for el in e.rowEls: el.release()
    e.rowEls = @[]
    e.rows = @[]
    e.carets = @[]
    e.parts = @[]
    e.path = surface.path
    let file = surface.path.rsplit({'/', '\\'}, maxsplit = 1)[^1]
    if file.len > 0 and file != z.editorFile:
      z.editorFile = file
      if not z.editorTab.isNil: r.setTextContent(z.editorTab, file)
  for i, row in wrapped.rows:
    let part = wrapped.parts[i]
    let last = part.part == part.parts - 1
    # The caret is on the display row holding its column, at the column
    # within that row.
    let within = max(1, z.caret.column) - part.startCol
    let caret = if z.caret.line > 0 and row.line == z.caret.line and
                   within >= 1 and (last or within <= row.text.len):
                  within else: 0
    if i < e.rows.len and sameRow(e.rows[i], row) and e.carets[i] == caret and
       e.parts[i] == part:
      continue
    let fresh = renderEditorRow(r, row, runs[i], caret,
                                if z.charPx > 0: z.charPx else: DefaultCharPx,
                                part.part, part.parts, part.startCol)
    inc z.rowsWritten
    if i < e.rowEls.len:
      r.insertBefore(e.rowsEl, fresh, e.rowEls[i])
      e.rowEls[i].release()
      e.rowEls[i] = fresh
      e.rows[i] = row
      e.carets[i] = caret
      e.parts[i] = part
    else:
      r.appendChild(e.rowsEl, fresh)
      e.rowEls.add fresh
      e.rows.add row
      e.carets.add caret
      e.parts.add part
  while e.rowEls.len > wrapped.rows.len:
    e.rowEls[^1].release()
    e.rowEls.setLen(e.rowEls.len - 1)
    e.rows.setLen(e.rows.len - 1)
    e.carets.setLen(e.carets.len - 1)
    e.parts.setLen(e.parts.len - 1)
  e.wrapColumns = z.wrapColumns
  if surface.rows.len == 0 and surface.report.len > 0:
    r.setAttribute(e.el, StateAttribute, "editor-report")
  else:
    r.setAttribute(e.el, StateAttribute, "live")

proc setCaret*(z: ZguiLeaves; line, column: int) =
  ## Put the editor's caret at `line`:`column` (line 0: no caret) and redraw
  ## the rows it left and reached.
  z.caret = EditorCaret(line: max(0, line), column: max(1, column))
  if line <= 0: z.caret = EditorCaret()
  if not z.editor.isNil: z.updateEditor(z.editor.surface)

proc measureCharPx(z: ZguiLeaves; row: ZguiNode): float =
  ## The code font's advance, off a drawn row's code text: its box's width
  ## over its characters.
  let r = z.renderer
  var code = r.firstChild(row)
  while not code.isNil and getAttribute(code, "class") != "ct-code":
    code = r.nextSibling(code)
  if code.isNil: return z.charPx
  let span = r.firstChild(code)
  if span.isNil: return z.charPx
  let text = textContent(span)
  let box = span.borderBox()
  if not box.ok or box.w <= 0 or text.len == 0: return z.charPx
  var chars = 0
  for _ in text.runes: inc chars
  if chars == 0: z.charPx else: float(box.w) / float(chars)

proc codeLeftOf(z: ZguiLeaves; row: ZguiNode): float =
  let r = z.renderer
  var code = r.firstChild(row)
  while not code.isNil and getAttribute(code, "class") != "ct-code":
    code = r.nextSibling(code)
  if code.isNil: return -1.0
  let box = code.borderBox()
  if box.ok: float(box.x) else: -1.0

proc editorPressAt*(z: ZguiLeaves; ev: ZguiEvent): bool =
  ## A press on an editor row: the caret goes to the line and column under
  ## the pointer (the gutter's press puts it at the line's start).
  let r = z.renderer
  if not z.editor.isNil and z.editor.frameActive:
    let at = z.editor.frame.positionAt(ev.x, ev.y)
    if at.line <= 0: return false
    if not z.onEditorPress.isNil: z.onEditorPress(at.line, at.column)
    return true
  var n = ev.target
  var guard = 0
  while not n.isNil and guard < 16:
    let line = getAttribute(n, EditorRowAttribute)
    if line.len > 0:
      var number = 0
      try: number = parseInt(line)
      except ValueError: return false
      let measured = z.measureCharPx(n)
      if measured > 0: z.charPx = measured
      let px = if z.charPx > 0: z.charPx else: DefaultCharPx
      let left = z.codeLeftOf(n)
      var column = if left < 0 or ev.x <= left: 1
                   else: int(round((ev.x - left) / px)) + 1
      # A display row of a wrapped line: its columns start where its piece
      # does, so a press on a continuation row lands in that row's text.
      let start = getAttribute(n, "data-ct-wrap-start")
      if start.len > 0:
        try: column += parseInt(start)
        except ValueError: discard
      let stop = getAttribute(n, "data-ct-wrap-end")
      if stop.len > 0:
        try: column = min(column, parseInt(stop))
        except ValueError: discard
      if not z.onEditorPress.isNil: z.onEditorPress(number, column)
      return true
    n = r.parentNode(n)
    inc guard
  false

# ---------------------------------------------------------------------------
# Panes
# ---------------------------------------------------------------------------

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
  result = ZguiLeaves(renderer: r, leafSet: leafSet, focusedPane: $paneEditor)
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
