## views/table_fit_native.nim — the table panes' fit for a native renderer
## that lays the panes out as the browser does (Horizontal-Overflow.md §5,
## §5.5): the passes the browser runs after layout, over any IsoNim renderer
## whose host can answer three questions about its layout and document:
##
##   * the Call Trace's fit (`fitNativeCallTrace`, the browser's
##     `table_fit_dom.fitCallTrace`) and its row advance;
##   * the State pane's fit (`fitNativeState`, the browser's
##     `table_fit_dom.fitState`), FIT, SHRINK or SCROLL;
##   * the cut cells (`markNativeCutCells`, the browser's
##     `table_overflow_dom.fitPass`): a cell whose drawn text does not fit
##     its width is marked `data-ct-cut`, and the app's stylesheet draws its
##     `…` (`components/table_overflow.styl`). The hover, the detail and the
##     `…` press are the browser module's; a native front-end routes pointer
##     input through its own procedures.
##
## The decision and the projection are `views/table_fit_plan`'s, shared with
## the browser. What differs is how the rows are measured: a native host
## supplies the measurements through two open procedures (`mixin`), which a
## host defines for its renderer (e.g. `zgui/zgui_view_support`):
##
##   * `layoutBoxOf(r, node): Box` — the node's laid-out border box in CSS
##     pixels (`list_scrubber_native.Box`), as of the last completed layout:
##     a node's left within another and a scroller's client width are read
##     off it;
##   * `charPxOf(r, node): float` — one character of the node's font, in CSS
##     pixels;
##   * `textOfNode(r, node): string` — the node's text content.
##
## Layout comes after the rows are built, so the host runs the pass once a
## frame is laid out (a post-layout hook, as it places the scrubbers), and
## again after a layout the pass changed. A renderer whose host defines
## neither never instantiates this module.

from std/unicode import runeLen
from std/strutils import contains

import ./table_fit_plan
import ./list_scrubber_native

export table_fit_plan

proc hasClass*[R, N](r: R; node: N; class: string): bool =
  mixin getAttribute
  (" " & r.getAttribute(node, "class") & " ").contains(" " & class & " ")

proc firstWithClass*[R, N](r: R; node: N; class: string): N =
  ## The first element at or under `node` (document order) whose class list
  ## holds `class`, or nil.
  mixin firstChild, nextSibling, isNil
  if r.hasClass(node, class):
    return node
  var child = r.firstChild(node)
  while not child.isNil:
    let found = r.firstWithClass(child, class)
    if not found.isNil:
      return found
    child = r.nextSibling(child)

proc closestWithAttribute*[R, N](r: R; node: N; name: string): N =
  ## `node` or its nearest ancestor carrying the attribute `name` (non-empty),
  ## or nil.
  mixin getAttribute, parentNode, isNil
  var at = node
  while not at.isNil:
    if r.getAttribute(at, name).len > 0:
      return at
    at = r.parentNode(at)

proc allWithAttribute*[R, N](r: R; node: N; name: string;
                             found: var seq[N]) =
  ## Every element at or under `node` (document order) carrying `name`.
  mixin firstChild, nextSibling, getAttribute, isNil
  if r.getAttribute(node, name).len > 0:
    found.add node
  var child = r.firstChild(node)
  while not child.isNil:
    r.allWithAttribute(child, name, found)
    child = r.nextSibling(child)

proc callRowsOf*[R, N](r: R; lines: N): seq[N] =
  ## The drawn call rows: `lines`' children that are `.calltrace-call-line`
  ## (not the guide layer).
  mixin firstChild, nextSibling, isNil
  var row = r.firstChild(lines)
  while not row.isNil:
    if r.hasClass(row, "calltrace-call-line"):
      result.add row
    row = r.nextSibling(row)

proc measureNativeCallRows*[R, N](r: R; lines: N;
                                  boxes: var seq[N]): seq[CallRowGeometry] =
  ## Each drawn row's geometry, from the host's layout; `boxes` the rows'
  ## call boxes, in the same order.
  mixin layoutBoxOf, charPxOf, getAttribute, isNil
  boxes.setLen(0)
  for row in r.callRowsOf(lines):
    let box = r.firstWithClass(row, "call-child-box")
    let text = r.firstWithClass(row, "call-text")
    if box.isNil or text.isNil:
      continue
    let rowBox: Box = r.layoutBoxOf(row)
    let boxBox: Box = r.layoutBoxOf(box)
    let textBox: Box = r.layoutBoxOf(text)
    result.add CallRowGeometry(
      textLeftPx: textBox.x - rowBox.x, boxLeftPx: boxBox.x - rowBox.x,
      charPx: r.charPxOf(text),
      calleeRunes: r.getAttribute(box, CalleeAttribute).runeLen,
      wholeRunes: r.getAttribute(box, CallFullTextAttribute).runeLen)
    boxes.add box

proc projectFitMode*[R, N](r: R; scroller, inner: N; fit: TableFit;
                           widthPx: int) =
  ## `table_fit_dom.applyMode` through the renderer: the mode on the
  ## scroller, the sideways scroll only in SCROLL (§4.1), the rows as wide
  ## as the plan lays them out there. An empty value removes a declaration
  ## (a native view opens unscrolled, so there is no scroll to reset).
  mixin setAttribute, setStyle
  r.setAttribute(scroller, TableFitAttribute, $fit.mode)
  if fit.overflows:
    r.setStyle(scroller, "overflow-x", "auto")
    r.setStyle(inner, "min-width", $widthPx & "px")
  else:
    r.setStyle(scroller, "overflow-x", "hidden")
    r.setStyle(inner, "min-width", "")

proc fitNativeCallTrace*[R, N](r: R; scroller, lines: N): CallTraceFitPlan =
  ## §5.5.3 / §5.5.5 over the drawn rows: measured from the host's layout,
  ## decided and projected as the browser's `fitCallTrace` does it — each
  ## call box `min-width: 0; max-width: <its share>px; overflow: hidden`,
  ## and the mode on the scroller.
  mixin layoutBoxOf, setStyle
  var boxes: seq[N]
  let rows = r.measureNativeCallRows(lines, boxes)
  if rows.len == 0:
    return
  let scrollerBox: Box = r.layoutBoxOf(scroller)
  result = planCallTraceFit(rows, scrollerBox.w)
  for i, box in boxes:
    r.setStyle(box, "min-width", "0")
    r.setStyle(box, "max-width", $result.boxMaxWidthPx[i] & "px")
    r.setStyle(box, "overflow", "hidden")
  r.projectFitMode(scroller, lines, result.fit, result.layoutPx)

proc measureNativeRowAdvance*[R, N](r: R; lines: N): float =
  ## The drawn call rows' advance in CSS pixels, from the host's layout, as
  ## the browser's `measureCallRowPitch` reads it (0 with no row).
  mixin layoutBoxOf
  let rows = r.callRowsOf(lines)
  var tops = newSeqOfCap[float](rows.len)
  var firstHeight = 0.0
  for i, row in rows:
    let b: Box = r.layoutBoxOf(row)
    if i == 0: firstHeight = b.h
    tops.add b.y
  rowAdvancePx(tops, firstHeight)

# ---------------------------------------------------------------------------
# The State pane (§5.5.3)
# ---------------------------------------------------------------------------

proc fixedAroundPx*[R, N](r: R; cell: N): float =
  ## A value cell's row less the value, as the browser's `fixedAroundPx`
  ## reads it: from the row's left (`[data-variable-name]`) to the cell, and
  ## from the cell to the right of its last drawn sibling (the type, the
  ## controls) — not the row's blank right part.
  mixin layoutBoxOf, parentNode, firstChild, nextSibling, isNil
  var host = r.closestWithAttribute(cell, "data-variable-name")
  let parent = r.parentNode(cell)
  if host.isNil: host = parent
  let hostBox: Box = r.layoutBoxOf(host)
  let cellBox: Box = r.layoutBoxOf(cell)
  var right = cellBox.x + cellBox.w
  if not parent.isNil:
    var sib = r.firstChild(parent)
    while not sib.isNil:
      if sib != cell:
        let b: Box = r.layoutBoxOf(sib)
        if b.w > 0.0: right = max(right, b.x + b.w)
      sib = r.nextSibling(sib)
  (cellBox.x - hostBox.x) + (right - (cellBox.x + cellBox.w))

proc fitNativeState*[R, N](r: R; container, rows: N): TableFit =
  ## §5.5.3 over the value rows: each row's floor is what is not its value
  ## and the value's first cells; in SCROLL the rows are as wide as the
  ## widest floor and the container scrolls sideways.
  mixin layoutBoxOf, charPxOf, textOfNode
  var cells: seq[N]
  r.allWithAttribute(rows, TableCellAttribute, cells)
  var geometry = newSeqOfCap[StateRowGeometry](cells.len)
  for cell in cells:
    geometry.add StateRowGeometry(fixedPx: r.fixedAroundPx(cell),
                                  charPx: r.charPxOf(cell),
                                  valueRunes: r.textOfNode(cell).runeLen)
  let containerBox: Box = r.layoutBoxOf(container)
  result = planStateFit(geometry, containerBox.w)
  r.projectFitMode(container, rows, result, result.compositeWidth)

# ---------------------------------------------------------------------------
# The cut cells (Part B, §5.1)
# ---------------------------------------------------------------------------

proc markNativeCutCells*[R, N](r: R; root: N): int =
  ## Every table cell under `root`: marked `data-ct-cut` (its column) when
  ## its drawn text does not fit its laid-out width, unmarked otherwise.
  ## Returns how many are cut. A cell with no box yet is left as it is.
  mixin layoutBoxOf, charPxOf, textOfNode, getAttribute, setAttribute,
        removeAttribute
  var cells: seq[N]
  r.allWithAttribute(root, TableCellAttribute, cells)
  for cell in cells:
    let b: Box = r.layoutBoxOf(cell)
    if b.w <= 0.0 and b.h <= 0.0:
      continue
    var drawn = r.getAttribute(cell, TableTextAttribute)
    if drawn.len == 0: drawn = r.textOfNode(cell)
    if cellIsCut(drawn, b.w, r.charPxOf(cell)):
      let column = cellColumn(r.getAttribute(cell, TableCellAttribute))
      if r.getAttribute(cell, TableCutAttribute) != column:
        r.setAttribute(cell, TableCutAttribute, column)
      inc result
    elif r.getAttribute(cell, TableCutAttribute).len > 0:
      r.removeAttribute(cell, TableCutAttribute)
