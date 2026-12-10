## views/isonim_cell_history_view.nim
##
## IsoNim DOM-rendering view for the Terminal Output Cell History panel.
##
## Spec: `codetracer-specs/spec/GUI/Core-Panes/Terminal-Output-Pane.md` §§5-6.
##
## Mirrors `isonim_pixel_history_view.nim` 1-to-1:
##   * header: `"Event <e> · Cell (<col>, <row>)"` + live glyph / fg / bg swatch
##   * clickable `.cell-history-entry` rows (`CellHistoryVM.activateEntry`)
##     jumping to Level 2 Originating Call Moment (falling back to Level 1)
##   * secondary Level 1 flush link (`CellHistoryVM.activateEmissionEntry`)
##   * `"Show value origin"` (`cell-history.show-value-origin`) action.

import std/[options, strutils]

import isonim/core/[computation, signals]
import isonim/testing/mock_dom

when defined(js):
  import isonim/web/dom_api as isonim_dom

import ../store/types
import ../viewmodels/terminal_output_model
import ../viewmodels/cell_history_vm

export signals, computation

proc displayIf(cond: bool): string =
  if cond: "block" else: "none"

proc el[R](r: R; tag, class: string): auto =
  mixin createElement, setAttribute
  result = r.createElement(tag)
  if class.len > 0:
    r.setAttribute(result, "class", class)

proc colorCssOf(c: TermColor; fallback: string): string =
  if c.kind == tckDefault:
    fallback
  else:
    termHex(c)

proc writeKindLabel(k: CellWriteKind): string =
  case k
  of cwkText: "glyph"
  of cwkStyle: "style"
  of cwkClear: "clear"
  of cwkScroll: "scroll"
  of cwkAltScreen: "alt-screen"
  of cwkResize: "resize"
  of cwkGraphics: "graphics"

proc originFileOf(entry: CellWriteRef): string =
  if entry.attribution.hasOrigin:
    entry.attribution.originLocation.file
  else:
    entry.attribution.flushLocation.file

proc originBaseName(path: string): string =
  let slash = path.rfind('/')
  if slash >= 0 and slash + 1 < path.len:
    path[slash + 1 .. ^1]
  else:
    path

proc originLineOf(entry: CellWriteRef): int =
  if entry.attribution.hasOrigin:
    entry.attribution.originLocation.line
  else:
    entry.attribution.flushLocation.line

proc stopClickProp[R, N](r: R; node: N; cb: proc()) =
  mixin addEventListener
  when defined(js):
    when N is isonim_dom.Element:
      proc stopProp(ev: isonim_dom.Event) {.importjs: "#.stopPropagation()".}
      r.addEventListener(node, "click", proc(ev: isonim_dom.Event) =
        stopProp(ev)
        cb())
    else:
      r.addEventListener(node, "click", proc() = cb())
  else:
    r.addEventListener(node, "click", proc() = cb())

proc renderSwatch[R, N](r: R; glyph: string; attrs: TermAttrs;
                        titleText: string): N =
  mixin setAttribute, setStyle, appendChild, createTextNode
  let box = el(r, "span", "cell-history-swatch")
  let fg = colorCssOf(attrs.fg, "#e6edf3")
  let bg = colorCssOf(attrs.bg, "#161b22")
  r.setAttribute(box, "title", titleText)
  r.setStyle(box, "display", "inline-flex")
  r.setStyle(box, "align-items", "center")
  r.setStyle(box, "justify-content", "center")
  r.setStyle(box, "min-width", "1.6em")
  r.setStyle(box, "height", "1.5em")
  r.setStyle(box, "padding", "0 4px")
  r.setStyle(box, "border-radius", "3px")
  r.setStyle(box, "border", "1px solid rgba(255,255,255,0.18)")
  r.setStyle(box, "font-family", "\"SpaceMono\", monospace")
  r.setStyle(box, "font-size", "12px")
  r.setStyle(box, "color", fg)
  r.setStyle(box, "background-color", bg)
  if attrs.bold:
    r.setStyle(box, "font-weight", "bold")
  if attrs.italic:
    r.setStyle(box, "font-style", "italic")
  r.appendChild(box, r.createTextNode(if glyph == " ": "\u00A0" else: glyph))
  box

proc renderCellHistoryPanel*[R, N](
    r: R; vm: CellHistoryVM;
    onShowValueOrigin: proc(index: int) {.closure.} = nil): N =
  ## Generic IsoNim view for the Cell History panel (works on MockRenderer &
  ## WebRenderer). Reactively tracks `selectedCell`, `entries`, `selectedEntry`.
  mixin createElement, setAttribute, clearChildren, appendChild,
        createTextNode, setStyle, addEventListener

  let panel = el(r, "div", "cell-history-component isonim-cell-history")
  r.setStyle(panel, "display", "flex")
  r.setStyle(panel, "flex-direction", "column")
  r.setStyle(panel, "height", "100%")
  r.setStyle(panel, "overflow", "hidden")
  r.setStyle(panel, "padding", "8px")
  r.setStyle(panel, "gap", "8px")
  r.setStyle(panel, "box-sizing", "border-box")

  let header = el(r, "div", "cell-history-header")
  r.setStyle(header, "display", "flex")
  r.setStyle(header, "align-items", "center")
  r.setStyle(header, "justify-content", "space-between")
  r.setStyle(header, "gap", "8px")
  r.setStyle(header, "padding-bottom", "6px")
  r.setStyle(header, "border-bottom", "1px solid rgba(255,255,255,0.12)")

  let headerLeft = el(r, "div", "cell-history-header-left")
  r.setStyle(headerLeft, "display", "flex")
  r.setStyle(headerLeft, "flex-direction", "column")
  r.setStyle(headerLeft, "gap", "2px")
  let titleEl = el(r, "span", "cell-history-title")
  r.setStyle(titleEl, "font-weight", "600")
  r.setStyle(titleEl, "font-size", "12px")
  r.appendChild(titleEl, r.createTextNode(CellHistoryHeading))
  let cellEl = el(r, "span", "cell-history-cell")
  r.setStyle(cellEl, "font-family", "\"SpaceMono\", monospace")
  r.setStyle(cellEl, "font-size", "11px")
  r.setStyle(cellEl, "opacity", "0.85")
  r.appendChild(headerLeft, titleEl)
  r.appendChild(headerLeft, cellEl)

  let liveBadge = el(r, "div", "cell-history-live-swatch")
  r.setStyle(liveBadge, "display", "flex")
  r.setStyle(liveBadge, "align-items", "center")
  r.setStyle(liveBadge, "gap", "6px")

  r.appendChild(header, headerLeft)
  r.appendChild(header, liveBadge)
  r.appendChild(panel, header)

  let emptyEl = el(r, "div", "cell-history-empty")
  r.setStyle(emptyEl, "opacity", "0.7")
  r.setStyle(emptyEl, "padding", "12px 4px")
  r.appendChild(emptyEl, r.createTextNode(CellHistoryEmptyText))
  r.appendChild(panel, emptyEl)

  let listEl = el(r, "div", "cell-history-list")
  r.setStyle(listEl, "display", "flex")
  r.setStyle(listEl, "flex-direction", "column")
  r.setStyle(listEl, "gap", "6px")
  r.setStyle(listEl, "overflow-y", "auto")
  r.setStyle(listEl, "flex", "1 1 auto")
  r.setStyle(listEl, "min-height", "0")
  r.appendChild(panel, listEl)

  # Reactive header + live glyph/fg/bg swatch
  createRenderEffect proc() =
    discard vm.selectedCell.val
    let entries = vm.entries.val
    let sel = vm.selectedEntry.val
    r.clearChildren(cellEl)
    r.appendChild(cellEl, r.createTextNode(vm.headerText()))
    r.clearChildren(liveBadge)
    if entries.len > 0:
      let activeIdx =
        if sel.isSome and sel.get >= 0 and sel.get < entries.len: sel.get
        else: entries.len - 1
      let active = entries[activeIdx]
      let g = glyphText(active.afterCh)
      let fgHex = colorCssOf(active.afterAttr.fg, "default")
      let bgHex = colorCssOf(active.afterAttr.bg, "default")
      r.appendChild(liveBadge, renderSwatch[R, N](
        r, g, active.afterAttr, "fg=" & fgHex & " bg=" & bgHex))
      let meta = el(r, "span", "cell-history-color-label")
      r.setStyle(meta, "font-family", "\"SpaceMono\", monospace")
      r.setStyle(meta, "font-size", "10px")
      r.setStyle(meta, "opacity", "0.78")
      r.appendChild(meta, r.createTextNode("fg " & fgHex & " · bg " & bgHex))
      r.appendChild(liveBadge, meta)

  # Reactive empty hint
  createRenderEffect proc() =
    r.setStyle(emptyEl, "display", displayIf(vm.showsEmptyHint()))

  # Reactive entry list
  createRenderEffect proc() =
    let entries = vm.entries.val
    let sel = vm.selectedEntry.val
    r.clearChildren(listEl)
    for i, entry in entries:
      let idx = i
      let isSelected = sel.isSome and sel.get == idx
      let row = el(r, "div",
        if isSelected: "cell-history-entry history-entry selected"
        else: "cell-history-entry history-entry")
      r.setAttribute(row, "role", "button")
      r.setAttribute(row, "tabindex", "0")
      r.setAttribute(row, "data-cell-history-index", $idx)
      r.setAttribute(row, "data-event-index", $entry.attribution.eventIndex)
      r.setAttribute(row, "data-write-kind", writeKindLabel(entry.kind))
      let oFile = originFileOf(entry)
      let oLine = originLineOf(entry)
      if oFile.len > 0:
        r.setAttribute(row, "data-origin-file", oFile)
      if oLine > 0:
        r.setAttribute(row, "data-origin-line", $oLine)
      r.setAttribute(row, "title",
        "Click to jump to " & attributionSummary(entry) &
        " (right-click: " & ShowValueOriginLabel & ")")
      r.setStyle(row, "display", "flex")
      r.setStyle(row, "flex-direction", "column")
      r.setStyle(row, "gap", "4px")
      r.setStyle(row, "padding", "6px 8px")
      r.setStyle(row, "border-radius", "4px")
      r.setStyle(row, "cursor", "pointer")
      r.setStyle(row, "text-align", "left")
      r.setStyle(row, "border",
        if isSelected: "1px solid rgba(88,166,255,0.85)"
        else: "1px solid rgba(255,255,255,0.12)")
      r.setStyle(row, "background",
        if isSelected: "rgba(88,166,255,0.14)"
        else: "rgba(255,255,255,0.03)")

      r.addEventListener(row, "click", proc() =
        discard vm.activateEntry(idx))

      # Top line: Event + kind + Level 2/1 attribution summary
      let top = el(r, "div", "cell-history-entry-main")
      r.setStyle(top, "display", "flex")
      r.setStyle(top, "align-items", "center")
      r.setStyle(top, "justify-content", "space-between")
      r.setStyle(top, "gap", "6px")

      let evBadge = el(r, "span", "cell-history-event")
      r.setStyle(evBadge, "font-family", "\"SpaceMono\", monospace")
      r.setStyle(evBadge, "font-size", "11px")
      r.setStyle(evBadge, "font-weight", "600")
      r.appendChild(evBadge, r.createTextNode(
        "Event " & $entry.attribution.eventIndex & " · " & writeKindLabel(entry.kind)))

      let attrEl = el(r, "span", "cell-history-attribution")
      r.setStyle(attrEl, "font-family", "\"SpaceMono\", monospace")
      r.setStyle(attrEl, "font-size", "11px")
      r.setStyle(attrEl, "color",
        if entry.attribution.hasOrigin: "#79c0ff" else: "#d2a8ff")
      r.appendChild(attrEl, r.createTextNode(attributionSummary(entry)))

      r.appendChild(top, evBadge)
      r.appendChild(top, attrEl)
      r.appendChild(row, top)

      # Middle line: glyph before -> after with fg/bg swatches (or graphics/resize detail)
      let mid = el(r, "div", "cell-history-transition")
      r.setStyle(mid, "display", "flex")
      r.setStyle(mid, "align-items", "center")
      r.setStyle(mid, "gap", "6px")
      r.setStyle(mid, "font-size", "11px")
      if entry.kind == cwkGraphics and entry.graphicsLabel.len > 0:
        let gBadge = el(r, "span", "cell-history-graphics-badge")
        r.setStyle(gBadge, "font-family", "\"SpaceMono\", monospace")
        r.setStyle(gBadge, "padding", "1px 5px")
        r.setStyle(gBadge, "border-radius", "3px")
        r.setStyle(gBadge, "background", "rgba(56,139,253,0.2)")
        r.appendChild(gBadge, r.createTextNode(entry.graphicsLabel))
        r.appendChild(mid, gBadge)
      else:
        r.appendChild(mid, renderSwatch[R, N](
          r, glyphText(entry.beforeCh), entry.beforeAttr, "Before"))
        let arrow = el(r, "span", "cell-history-arrow")
        r.setStyle(arrow, "opacity", "0.65")
        r.appendChild(arrow, r.createTextNode("→"))
        r.appendChild(mid, arrow)
        r.appendChild(mid, renderSwatch[R, N](
          r, glyphText(entry.afterCh), entry.afterAttr, "After"))
      if oFile.len > 0:
        let locSpan = el(r, "span", "cell-history-location")
        r.setAttribute(locSpan, "title", if oLine > 0: oFile & ":" & $oLine else: oFile)
        r.setStyle(locSpan, "font-family", "\"SpaceMono\", monospace")
        r.setStyle(locSpan, "font-size", "10px")
        r.setStyle(locSpan, "opacity", "0.78")
        r.setStyle(locSpan, "margin-left", "auto")
        let base = originBaseName(oFile)
        let locLabel =
          if oLine > 0: base & ":" & $oLine else: base
        r.appendChild(locSpan, r.createTextNode(locLabel))
        r.appendChild(mid, locSpan)
      r.appendChild(row, mid)

      # Footer actions: secondary Level 1 flush button + Show value origin
      let actions = el(r, "div", "cell-history-actions")
      r.setStyle(actions, "display", "flex")
      r.setStyle(actions, "align-items", "center")
      r.setStyle(actions, "gap", "6px")
      r.setStyle(actions, "margin-top", "2px")
      if entry.attribution.hasOrigin:
        let flushBtn = el(r, "button", "cell-history-flush-btn")
        r.setAttribute(flushBtn, "type", "button")
        r.setAttribute(flushBtn, "data-cell-history-emission", $idx)
        r.setStyle(flushBtn, "font-size", "10px")
        r.setStyle(flushBtn, "padding", "2px 7px")
        r.setStyle(flushBtn, "border-radius", "3px")
        r.setStyle(flushBtn, "border", "1px solid rgba(255,255,255,0.18)")
        r.setStyle(flushBtn, "background", "rgba(255,255,255,0.06)")
        r.setStyle(flushBtn, "color", "#c9d1d9")
        r.setStyle(flushBtn, "cursor", "pointer")
        r.appendChild(flushBtn, r.createTextNode("Jump to flush (L1)"))
        stopClickProp[R, N](r, flushBtn, proc() =
          discard vm.activateEmissionEntry(idx))
        r.appendChild(actions, flushBtn)

      let originBtn = el(r, "button", "cell-history-origin-btn")
      r.setAttribute(originBtn, "type", "button")
      r.setAttribute(originBtn, "data-cell-history-origin", $idx)
      r.setStyle(originBtn, "font-size", "10px")
      r.setStyle(originBtn, "padding", "2px 7px")
      r.setStyle(originBtn, "border-radius", "3px")
      r.setStyle(originBtn, "border", "1px solid rgba(255,255,255,0.18)")
      r.setStyle(originBtn, "background", "rgba(255,255,255,0.06)")
      r.setStyle(originBtn, "color", "#c9d1d9")
      r.setStyle(originBtn, "cursor", "pointer")
      r.appendChild(originBtn, r.createTextNode(ShowValueOriginLabel))
      stopClickProp[R, N](r, originBtn, proc() =
        if not onShowValueOrigin.isNil:
          onShowValueOrigin(idx))
      r.appendChild(actions, originBtn)
      r.appendChild(row, actions)

      r.appendChild(listEl, row)

  panel
