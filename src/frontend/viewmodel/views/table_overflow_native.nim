## views/table_overflow_native.nim — PLAT-70 Part B (Horizontal-Overflow.md
## §5) for a native renderer that lays the panes out as the browser does:
## the table panes' cut cells, their full text on hover and under the row,
## and the `…` press — `views/table_overflow_dom` over any IsoNim renderer
## whose host answers for its layout and its pointer.
##
## The decisions are the shared ViewModel's (`viewmodels/table_overflow`),
## exactly as in the browser: `fitCell` / `fitCellAs` cut a cell, the
## `HoverClock` times the tooltip, the `DetailToggle` holds the one open row,
## `detailView` / `tooltipView` lay their text out. A pane opts in with the
## same markup (`data-ct-cell="<pane>|<key>|<column>"`, `data-ct-full`,
## `data-ct-text`) and `attachNativeTableOverflow`.
##
## What a native host supplies (open procedures, `mixin`; e.g.
## `zgui/zgui_view_support`):
##
##   * the layout pass (`attachNativeLayoutPass`): the cells are fitted and
##     the open detail drawn after every layout;
##   * the layout: `layoutBoxOf(r, n): Box` (CSS px), `contentBoxOf(r, n):
##     Box` (the box a cell's text is cut in), `charPxOf(r, n)`,
##     `textOfNode(r, n)`;
##   * the pointer: `onNativePointer(r, node, event, handler)` — a
##     capturing listener for the hover (the handler gets the event's
##     position in CSS px and its target, and answers whether it consumed
##     the event); and `onNativePress(r, node, hitTest)` — the window's press
##     routing (§5.3): the view's hit test names the element pressed (a cut
##     cell's `…`, carrying `list.show-detail`) and the procedure for it, and
##     the host resolves the press through its pointer keymap, runs the
##     procedure when the press resolves to that operation, and keeps the
##     click that ends the press from going further, as the browser's router
##     does for `views/table_overflow_dom`;
##   * a timer, `afterMs(r, ms, f)`, and the layer a tooltip is drawn in,
##   `tooltipLayerOf(r, n)` (the browser draws it on `body`, `position:
##     fixed`).

from std/unicode import runeLen
from std/strutils import split, contains
from std/monotimes import getMonoTime, ticks

import ../viewmodels/table_overflow
import ./table_fit_plan
import ./table_fit_native
import ./list_scrubber_native
from ../input/element_press import NativeElementHit

export table_overflow

const
  TableFullAttribute* = "data-ct-full"
    ## A cell's whole text.
  TableRichTooltipAttribute* = "data-ct-rich-tooltip"
    ## Marks a cell whose full value carries a structured multi-line preview
    ## (such as a Nim AST `treeRepr`) that should show on hover even when the
    ## cell's inline summary fits without horizontal truncation.
  TableFullOfAttribute = "data-ct-full-of"
    ## The drawn text a lazily asked `data-ct-full` belongs to.
  MidCutTextAttribute = "data-ct-mid-text"
    ## The text this pass drew in a cell cut in its middle (PLAT-71).
  MidCutOfAttribute = "data-ct-mid-of"
    ## The text the view drew there, which the cut stands for.
  TableDetailClass* = "ct-table-detail"
  TableTooltipClass* = "ct-table-tooltip"
  ShowDetailOperation* = "list.show-detail"

type
  NativeTablePane*[N] = ref object
    ## One pane opted in: its root, its name in the shared model, how a cell
    ## finds its row.
    root*: N
    pane*: string
    rowClass*: string
      ## A row is the cell's nearest ancestor with this class; "" for the
      ## cell's parent (a table row's cell).
    tableRows*: bool
      ## The rows are `tr`s: a detail is a `tr > td[colspan]`.
    fullValueOf*: proc(key: string): string
      ## The pane's whole value of row `key`, for a cell carrying no
      ## `data-ct-full`, asked once the cell is found cut.
    pressedKey*: string
      ## The row last pressed: `list.show-detail`'s row with no selection.
    detail: N
      ## The detail this pane drew, nil for none.
    detailSignature: string

var
  nativeHover: HoverClock
    ## §5.3's clock over the native panes (one pointer).
  nativeHoverSerial = 0
    ## Bumped on every hover change: a timer armed for an earlier one does
    ## nothing.
  nativeOpenDetail*: DetailToggle
    ## The one open row across the native panes.
  nativeTooltipSignature*: string
    ## `<key>|<column>` of the shown tooltip, "" for none (what a reader of
    ## the native front-end asks).

proc nowMs(): int64 = getMonoTime().ticks div 1_000_000

# ---------------------------------------------------------------------------
# Cells
# ---------------------------------------------------------------------------

func cellParts*(key: string): tuple[pane, key, column: string] =
  let s = key.split('|')
  if s.len >= 3: (s[0], s[1], s[2]) else: ("", "", "")

proc drawnOf[R, N](r: R; cell: N): string =
  mixin getAttribute, textOfNode
  result = r.getAttribute(cell, TableTextAttribute)
  if result.len == 0: result = r.textOfNode(cell)

proc fullOf*[R, N](r: R; cell: N): string =
  ## The cell's whole text: `data-ct-full`, else what it draws.
  mixin getAttribute
  result = r.getAttribute(cell, TableFullAttribute)
  if result.len == 0: result = r.drawnOf(cell)

proc cellsOf*[R, N](r: R; cell: N): int =
  ## How many characters of its font the cell's content box holds.
  mixin contentBoxOf, charPxOf
  let b: Box = r.contentBoxOf(cell)
  cellsIn(b.w, r.charPxOf(cell))

proc hasBox[R, N](r: R; n: N): bool =
  mixin layoutBoxOf
  let b: Box = r.layoutBoxOf(n)
  b.w > 0.0 or b.h > 0.0

proc setAttr[R, N](r: R; n: N; name, value: string) =
  ## Writes only a CHANGED value, as the browser module does.
  mixin getAttribute, setAttribute
  if r.getAttribute(n, name) != value:
    r.setAttribute(n, name, value)

proc clearAttr[R, N](r: R; n: N; name: string) =
  mixin getAttribute, removeAttribute
  if r.getAttribute(n, name).len > 0:
    r.removeAttribute(n, name)

proc middleCutPass[R, N](r: R; cell: N; kind: CutKind; column: string) =
  ## PLAT-71: a column cut in its middle (a path) or never cut silently (a
  ## number) draws the shared presenter's text, as the browser's
  ## `middleCutPass` does; the text the view drew is kept while the cut is
  ## shown.
  mixin getAttribute, textOfNode, setTextContent
  let shown = r.textOfNode(cell)
  var whole = shown
  let keptOf = r.getAttribute(cell, MidCutOfAttribute)
  if keptOf.len > 0 and r.getAttribute(cell, MidCutTextAttribute) == shown:
    whole = keptOf
  let fitted = fitCellAs(whole, r.cellsOf(cell), kind)
  if fitted.truncated:
    if shown != fitted.text: r.setTextContent(cell, fitted.text)
    r.setAttr(cell, MidCutTextAttribute, fitted.text)
    r.setAttr(cell, MidCutOfAttribute, whole)
    r.setAttr(cell, TableFullAttribute, whole)
    r.setAttr(cell, TableCutAttribute, column)
  else:
    if shown != whole: r.setTextContent(cell, whole)
    r.clearAttr(cell, MidCutTextAttribute)
    r.clearAttr(cell, MidCutOfAttribute)
    r.clearAttr(cell, TableCutAttribute)

proc fitPass*[R, N](r: R; t: NativeTablePane[N]): int =
  ## §5.1: every laid-out cell's verdict from the shared fit, marked
  ## (`data-ct-cut`, its column); a cut cell's whole value asked of the pane.
  ## Returns how many cells are cut.
  mixin getAttribute
  var cells: seq[N]
  r.allWithAttribute(t.root, TableCellAttribute, cells)
  for cell in cells:
    if not r.hasBox(cell): continue
    let parts = cellParts(r.getAttribute(cell, TableCellAttribute))
    let kind = cutKindOf(parts.pane, parts.column)
    if kind != ckEnd and r.getAttribute(cell, TableTextAttribute).len == 0:
      r.middleCutPass(cell, kind, parts.column)
      if r.getAttribute(cell, TableCutAttribute).len > 0: inc result
      continue
    let drawn = r.drawnOf(cell)
    let rich = r.getAttribute(cell, TableRichTooltipAttribute).len > 0
    let truncated = fitCell(drawn, r.cellsOf(cell)).truncated
    if truncated or rich:
      if not t.fullValueOf.isNil and
          r.getAttribute(cell, TableFullOfAttribute) != drawn:
        let whole = t.fullValueOf(parts.key)
        r.setAttr(cell, TableFullAttribute, if whole.len > 0: whole else: drawn)
        r.setAttr(cell, TableFullOfAttribute, drawn)
    if truncated:
      r.setAttr(cell, TableCutAttribute, parts.column)
      inc result
    else:
      r.clearAttr(cell, TableCutAttribute)

proc cellOfRow*[R, N](r: R; t: NativeTablePane[N]; key, column: string): N =
  mixin getAttribute
  var cells: seq[N]
  r.allWithAttribute(t.root, TableCellAttribute, cells)
  for cell in cells:
    let p = cellParts(r.getAttribute(cell, TableCellAttribute))
    if p.key == key and (column.len == 0 or p.column == column):
      return cell

proc rowOf*[R, N](r: R; t: NativeTablePane[N]; cell: N): N =
  mixin parentNode, isNil
  if t.rowClass.len == 0: return r.parentNode(cell)
  var at = cell
  while not at.isNil:
    if r.hasClass(at, t.rowClass): return at
    at = r.parentNode(at)
  cell

# ---------------------------------------------------------------------------
# The detail under a row (§5.3)
# ---------------------------------------------------------------------------

proc removeDetail[R, N](r: R; t: NativeTablePane[N]) =
  mixin parentNode, removeChild, isNil
  if not t.detail.isNil:
    let parent = r.parentNode(t.detail)
    if not parent.isNil: r.removeChild(parent, t.detail)
    t.detail = default(N)
    t.detailSignature = ""

proc renderDetail*[R, N](r: R; t: NativeTablePane[N]) =
  ## The open row's full text under it, wrapped in its cell's width and
  ## capped (`detailView`), as the browser's `renderDetail` draws it. A
  ## detail drawn as it would be drawn again is left in place.
  mixin createElement, createTextNode, setAttribute, setStyle, appendChild,
        insertBefore, nextSibling, parentNode, layoutBoxOf, isNil
  if not nativeOpenDetail.isOpenIn(t.pane):
    r.removeDetail(t)
    return
  let cell = r.cellOfRow(t, nativeOpenDetail.key, nativeOpenDetail.column)
  if cell.isNil:
    r.removeDetail(t)
    return
  let row = r.rowOf(t, cell)
  let rowBox: Box = r.layoutBoxOf(row)
  let rootBox: Box = r.layoutBoxOf(t.root)
  let bodyRows = int(rootBox.h / max(1.0, rowBox.h))
  let view = detailView(r.fullOf(cell), max(1, r.cellsOf(cell)), bodyRows, "")
  let cellBox: Box = r.layoutBoxOf(cell)
  let indent = int(cellBox.x - rowBox.x)
  var signature = nativeOpenDetail.key & "|" & $indent
  for line in view.lines: signature.add "\n" & line
  if not t.detail.isNil and t.detailSignature == signature and
      r.nextSibling(row) == t.detail:
    return
  r.removeDetail(t)
  let box = r.createElement(if t.tableRows: "tr" else: "div")
  r.setAttribute(box, "class", TableDetailClass)
  r.setAttribute(box, "data-ct-detail", nativeOpenDetail.key)
  var host = box
  if t.tableRows:
    host = r.createElement("td")
    r.setAttribute(host, "colspan", "99")
    r.appendChild(box, host)
  r.setStyle(host, "padding-left", $indent & "px")
  for line in view.lines:
    let l = r.createElement("div")
    r.setAttribute(l, "class", "ct-table-detail-line")
    r.appendChild(l, r.createTextNode(line))
    r.appendChild(host, l)
  r.insertBefore(r.parentNode(row), box, r.nextSibling(row))
  t.detail = box
  t.detailSignature = signature

proc toggleNativeDetail*[R, N](r: R; t: NativeTablePane[N];
                               key, column: string): bool =
  ## §5.3: the row's full text under it; again closes it; one at a time.
  result = nativeOpenDetail.toggleDetail(t.pane, key, column)
  r.renderDetail(t)

# ---------------------------------------------------------------------------
# The tooltip (§5.3)
# ---------------------------------------------------------------------------

proc hideTooltip[R, N](r: R; layer: N) =
  mixin removeChild, firstChild, nextSibling, getAttribute, isNil
  nativeTooltipSignature = ""
  var at = r.firstChild(layer)
  while not at.isNil:
    let next = r.nextSibling(at)
    if r.hasClass(at, TableTooltipClass): r.removeChild(layer, at)
    at = next

proc windowBoxOf[R, N](r: R; n: N): Box =
  mixin parentNode, layoutBoxOf, isNil
  var top = n
  while true:
    let up = r.parentNode(top)
    if up.isNil: break
    top = up
  r.layoutBoxOf(top)

proc showTooltip[R, N](r: R; cell: N) =
  ## The full text near the cell after the pointer rested on it: below it,
  ## or above it when it would leave the window.
  mixin tooltipLayerOf, createElement, createTextNode, setAttribute, setStyle,
        appendChild, layoutBoxOf, charPxOf
  let layer = r.tooltipLayerOf(cell)
  r.hideTooltip(layer)
  let c: Box = r.layoutBoxOf(cell)
  let w: Box = r.windowBoxOf(cell)
  let charPx = max(1.0, r.charPxOf(cell))
  let rowH = max(1.0, c.h)
  let view = tooltipView(nativeHover.full, int(w.w / charPx), int(w.h / rowH), "")
  let box = r.createElement("div")
  r.setAttribute(box, "class", TableTooltipClass)
  r.setAttribute(box, "data-ct-cell-tooltip",
                 nativeHover.key & "|" & nativeHover.column)
  for line in view.lines:
    let l = r.createElement("div")
    r.setAttribute(l, "class", "ct-table-tooltip-line")
    r.appendChild(l, r.createTextNode(line))
    r.appendChild(box, l)
  let below = c.y + c.h
  let h = float(view.lines.len) * rowH
  let top = if below + h <= w.h: below else: max(0.0, c.y - h)
  r.setStyle(box, "left", $int(max(0.0, c.x)) & "px")
  r.setStyle(box, "top", $int(top) & "px")
  r.appendChild(layer, box)
  nativeTooltipSignature = nativeHover.key & "|" & nativeHover.column

proc dismissNativeHover*[R, N](r: R; anyNode: N) =
  ## A key or a press (§5.3).
  mixin tooltipLayerOf
  discard nativeHover.dismiss()
  inc nativeHoverSerial
  r.hideTooltip(r.tooltipLayerOf(anyNode))

# ---------------------------------------------------------------------------
# The pointer
# ---------------------------------------------------------------------------

proc cellAt[R, N](r: R; t: NativeTablePane[N]; target: N): N =
  ## The table cell `target` is in, inside this pane, or nil.
  mixin isNil
  result = r.closestWithAttribute(target, TableCellAttribute)

proc onEllipsis*[R, N](r: R; cell: N; x: float): bool =
  ## Whether a press at `x` is on a cut cell's `…`: its last character.
  mixin getAttribute, layoutBoxOf, charPxOf, isNil
  if cell.isNil or r.getAttribute(cell, TableCutAttribute).len == 0:
    return false
  let b: Box = r.layoutBoxOf(cell)
  let right = b.x + b.w
  x >= right - 1.5 * r.charPxOf(cell) and x <= right

proc onMove[R, N](r: R; t: NativeTablePane[N]; target: N) =
  mixin getAttribute, afterMs, tooltipLayerOf, isNil
  let cell = r.cellAt(t, target)
  let cut = not cell.isNil and (
    r.getAttribute(cell, TableCutAttribute).len > 0 or
    r.getAttribute(cell, TableRichTooltipAttribute).len > 0)
  let now = nowMs()
  let changed =
    if cut:
      let p = cellParts(r.getAttribute(cell, TableCellAttribute))
      nativeHover.pointerOver(p.pane, p.key, p.column, r.fullOf(cell), true, now)
    else:
      nativeHover.pointerOver("", "", "", "", false, now)
  if changed:
    r.hideTooltip(r.tooltipLayerOf(t.root))
  let due = nativeHover.dueMs
  if cut and due >= 0:
    inc nativeHoverSerial
    let serial = nativeHoverSerial
    r.afterMs(int(max(0'i64, due - now)), proc() =
      # The timer elapsed the rest: the clock is told it is due.
      if serial == nativeHoverSerial and nativeHover.tick(nativeHover.dueMs):
        r.showTooltip(cell))

func paneKindOfTable*(tablePane: string): string =
  ## The pane kind a table pane's press is routed in (`scope_path.PaneKinds`):
  ## the table panes' own names (`table_overflow`) are another spelling.
  case tablePane
  of VariablesTablePane: "state"
  of EventLogTablePane: "eventLog"
  of CallTraceTablePane: "calltrace"
  else: tablePane

proc attachNativeTableOverflow*[R, N](r: R; root: N; pane: string;
                                      rowClass = ""; tableRows = false;
                                      fullValueOf: proc(key: string): string = nil):
                                      NativeTablePane[N] =
  ## Opt `root` (a pane's element) in: its marked cells are fitted after
  ## every layout, hovered, and pressed on their `…`.
  mixin attachNativeLayoutPass, onNativePointer, onNativePress, getAttribute
  let t = NativeTablePane[N](root: root, pane: pane, rowClass: rowClass,
                             tableRows: tableRows, fullValueOf: fullValueOf)
  attachNativeLayoutPass(r, root, proc() =
    discard r.fitPass(t)
    r.renderDetail(t))
  onNativePointer(r, root, "pointermove", proc(x, y: float; target: N): bool =
    r.onMove(t, target)
    false)
  onNativePointer(r, root, "pointerleave", proc(x, y: float; target: N): bool =
    if nativeHover.pointerOver("", "", "", "", false, nowMs()):
      inc nativeHoverSerial
      r.hideTooltip(r.tooltipLayerOf(t.root))
    false)
  onNativePress(r, root, proc(x, y: float; target: N): NativeElementHit =
    # The hit test (§5.3): a press dismisses the hover; on a cut cell's `…`
    # it names the element, the operation it carries (the browser's
    # `list.show-detail`) and the procedure that opens (or closes) its row's
    # detail. The host's router decides whether the press runs it.
    r.dismissNativeHover(t.root)
    let cell = r.cellAt(t, target)
    if cell.isNil: return
    let p = cellParts(r.getAttribute(cell, TableCellAttribute))
    t.pressedKey = p.key
    if r.onEllipsis(cell, x):
      let (key, column) = (p.key, p.column)
      result = NativeElementHit(pane: paneKindOfTable(t.pane), kind: "value",
                                operation: ShowDetailOperation,
                                run: proc(): bool =
                                  r.toggleNativeDetail(t, key, column)))
  t
