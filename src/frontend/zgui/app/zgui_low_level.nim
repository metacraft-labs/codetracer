## zgui/app/zgui_low_level.nim — the Low Level Code pane of the zgui window:
## the shared `LowLevelCodeVM`'s listing (the stop's machine code, or the C
## a Nim line compiled to), drawn as zgui elements.
##
## What the pane says is the ViewModel's: the header's statements
## (`errorMessage`, `addressText`, `steppingText`, `mappingNotice`) and the
## rows (`displayRows`: each run of instructions after the source line it
## came from, the execution pointer, the rows the debugger's line marks).
## This module only draws them, and draws each fact so a reader can see it:
##
##   * the header is one band at the top of the pane, on its own ground, and
##     on the focus colour while the listing has the keyboard — a step then
##     goes by instruction, which is what the header says;
##   * an instruction row is the execution pointer's `▶`, the offset and the
##     instruction; a row the debugger's line marks (`active`) is drawn on
##     the active ground, a source line's row on a ground of its own.
##
## The listing can be long (a whole function, or every C line of a module),
## so the rows drawn are a window of it: the rows around the execution
## pointer, else around the first marked row, as many as the pane holds.

import std/[strutils]

import isonim_zgui/renderer

import isonim/core/signals
import viewmodels/low_level_code_vm

const
  LowLevelRowPx* = 18
  LowLevelWindowRows* = 120
    ## At most this many rows are drawn at once; the pane clips the rest.

  LowLevelPaneAttribute* = "data-ct-low-level"
  LowLevelRowKindAttribute* = "data-ct-ll-kind"
  LowLevelRowIndexAttribute* = "data-ct-ll-index"
  LowLevelActiveAttribute* = "data-ct-ll-active"
  LowLevelExecutingAttribute* = "data-ct-ll-executing"

  ZguiLowLevelCss* = """
.ct-ll-body { display: flex; flex-direction: column; padding: 0; }
.ct-ll { display: flex; flex-direction: column; flex: 1 1 0; min-height: 0;
  overflow: hidden; }
.ct-ll-header { display: flex; flex-direction: column; flex-shrink: 0;
  padding: 3px 8px; background-color: #2d2d30; color: #cccccc; }
.ct-ll-header-focused { background-color: #094771; color: #ffffff; }
.ct-ll-note { height: 18px; line-height: 18px; white-space: nowrap; }
.ct-ll-rows { display: flex; flex-direction: column; flex: 1 1 0;
  min-height: 0; overflow: hidden; font-family: monospace; font-size: 13px; }
.ct-ll-row { display: flex; flex-direction: row; flex-shrink: 0;
  height: 18px; line-height: 18px; white-space: nowrap; overflow: hidden; }
.ct-ll-source { background-color: #1e1e1e; color: #9d9d9d; }
.ct-ll-active { background-color: #264f78; }
.ct-ll-ptr { width: 14px; flex-shrink: 0; color: #ffcc00; }
.ct-ll-offset { min-width: 5em; flex-shrink: 0; padding-right: 1em;
  color: #9d9d9d; }
.ct-ll-text { flex: 1 1 0; min-width: 0; white-space: pre; overflow: hidden;
  color: #d4d4d4; }
.ct-ll-empty { color: #9d9d9d; padding: 6px; }
"""
    ## The pane's look. The header's two grounds are told apart by a reader
    ## (focused or not); so are the instruction, active and source grounds.
    ## The offset cell fits its text, as the desktop's `minmax(5em,
    ## max-content)` column does, with 1em after it: a native listing's
    ## offset is a runtime address of 15 to 20 digits, which a fixed column
    ## cut off under the mnemonic.

type
  ZguiLowLevel* = ref object
    ## The drawn pane: its element, its header and its rows.
    renderer*: ZguiRenderer
    el*: ZguiNode
    header*: ZguiNode
    rowsEl*: ZguiNode
    rowEls*: seq[ZguiNode]
    rows*: seq[LowLevelRowView]
      ## The rows drawn, in order (a window of `vm.displayRows`).
    firstRow*: int
      ## The index in `displayRows` of the first row drawn.
    focused*: bool
    notes*: seq[string]
      ## The header's statements, as drawn.
    onPress*: proc() {.closure.}
      ## A press anywhere in the pane: the host gives it the keyboard.

proc textEl(r: ZguiRenderer; cls, text: string): ZguiNode =
  result = r.createElement("span")
  if cls.len > 0: r.setAttribute(result, "class", cls)
  r.appendChild(result, r.createTextNode(text))

proc headerNotes*(vm: LowLevelCodeVM): seq[string] =
  ## The header's statements, in order: an error, the load address, what a
  ## step does, why the listing is not kept in step.
  if vm.isNil: return @["low-level code has no ViewModel"]
  if vm.errorMessage.val.len > 0: result.add vm.errorMessage.val
  if vm.address.val > 0: result.add addressText(vm.address.val)
  result.add vm.steppingText
  let notice = vm.mappingNotice
  if notice.len > 0: result.add notice

func instructionText*(row: LowLevelRowView): string =
  ## An instruction row's text: the instruction, its operands, the rest.
  result = row.name
  if row.args.len > 0: result.add " " & row.args
  if row.other.len > 0: result.add " " & row.other

proc windowStart*(rows: seq[LowLevelRowView]; capacity: int): int =
  ## The first row drawn: a few rows above the execution pointer, else above
  ## the first row the debugger's line marks, else the listing's top.
  var target = -1
  for i, row in rows:
    if row.kind == lrkInstruction and row.executing:
      target = i
      break
  if target < 0:
    for i, row in rows:
      if row.active:
        target = i
        break
  if target < 0: return 0
  let lead = max(0, min(4, capacity div 4))
  max(0, min(target - lead, rows.len - max(1, capacity)))

proc renderRow(r: ZguiRenderer; row: LowLevelRowView): ZguiNode =
  result = r.createElement("div")
  var cls = "ct-ll-row"
  if row.kind == lrkSource: cls.add " ct-ll-source"
  elif row.active: cls.add " ct-ll-active"
  r.setAttribute(result, "class", cls)
  r.setAttribute(result, LowLevelRowKindAttribute, $row.kind)
  r.setAttribute(result, LowLevelRowIndexAttribute, $row.index)
  r.setAttribute(result, LowLevelActiveAttribute, $row.active)
  r.setAttribute(result, LowLevelExecutingAttribute, $row.executing)
  case row.kind
  of lrkSource:
    r.appendChild(result, textEl(r, "ct-ll-ptr", " "))
    r.appendChild(result, textEl(r, "ct-ll-offset", $row.line))
    r.appendChild(result, textEl(r, "ct-ll-text", row.text))
  of lrkInstruction:
    r.appendChild(result, textEl(r, "ct-ll-ptr",
                                 if row.executing: "▶" else: " "))
    r.appendChild(result, textEl(r, "ct-ll-offset", row.offsetText))
    r.appendChild(result, textEl(r, "ct-ll-text", instructionText(row)))

proc paintHeader(p: ZguiLowLevel) =
  p.renderer.setAttribute(p.header, "class",
    if p.focused: "ct-ll-header ct-ll-header-focused" else: "ct-ll-header")
  p.renderer.setAttribute(p.el, "data-ct-focused", $p.focused)

proc update*(p: ZguiLowLevel; vm: LowLevelCodeVM; capacity = 60) =
  ## Draw the ViewModel's current listing: the header's statements and the
  ## window of rows around the execution pointer.
  let r = p.renderer
  let notes = headerNotes(vm)
  if notes != p.notes:
    r.clearChildren(p.header)
    for n in notes: r.appendChild(p.header, textEl(r, "ct-ll-note", n))
    p.notes = notes
  p.paintHeader()
  let all = if vm.isNil: newSeq[LowLevelRowView]() else: vm.displayRows()
  let cap = clamp(capacity, 1, LowLevelWindowRows)
  let first = windowStart(all, cap)
  let rows = if all.len == 0: newSeq[LowLevelRowView]()
             else: all[first .. min(all.high, first + cap - 1)]
  if rows == p.rows and first == p.firstRow and p.rowEls.len == rows.len and
     (rows.len > 0 or p.rowEls.len == 0):
    return
  r.clearChildren(p.rowsEl)
  p.rowEls = @[]
  for row in rows:
    let el = renderRow(r, row)
    r.appendChild(p.rowsEl, el)
    p.rowEls.add el
  if rows.len == 0:
    let empty = if vm.isNil: "" else: vm.emptyText
    if empty.len > 0: r.appendChild(p.rowsEl, textEl(r, "ct-ll-empty", empty))
  p.rows = rows
  p.firstRow = first

proc setFocused*(p: ZguiLowLevel; focused: bool) =
  if p.focused != focused:
    p.focused = focused
    p.paintHeader()

proc renderLowLevel*(r: ZguiRenderer; vm: LowLevelCodeVM): ZguiLowLevel =
  ## The pane's element, drawn from `vm`.
  result = ZguiLowLevel(renderer: r, firstRow: -1)
  let p = result
  p.el = r.createElement("div")
  r.setAttribute(p.el, "class", "ct-ll")
  r.setAttribute(p.el, LowLevelPaneAttribute, "true")
  p.header = r.createElement("div")
  r.setAttribute(p.header, "class", "ct-ll-header")
  r.setAttribute(p.header, "data-ct-ll-header", "true")
  r.appendChild(p.el, p.header)
  p.rowsEl = r.createElement("div")
  r.setAttribute(p.rowsEl, "class", "ct-ll-rows")
  r.appendChild(p.el, p.rowsEl)
  addListener(p.el, "click", proc(ev: ZguiEvent): uint32 =
    if not p.onPress.isNil: p.onPress()
    1'u32)
  p.update(vm)

proc rowCapacity*(p: ZguiLowLevel): int =
  ## How many rows the pane's body holds, read off the box zgui laid it out
  ## in; the window's default before the first layout.
  let box = p.rowsEl.borderBox()
  if not box.ok or box.h <= 0: return 60
  max(1, int(box.h) div LowLevelRowPx)

func executingIndex*(p: ZguiLowLevel): int =
  ## The listing index of the instruction drawn with the execution pointer,
  ## -1 when none of the drawn rows is it.
  for row in p.rows:
    if row.kind == lrkInstruction and row.executing: return row.index
  -1

func describeRows*(p: ZguiLowLevel): seq[string] =
  ## The drawn rows as text, for the facts a test reads.
  for row in p.rows:
    case row.kind
    of lrkSource: result.add "src " & $row.line & " " & row.text.strip
    of lrkInstruction: result.add row.offsetText & " " & instructionText(row)
