## views/isonim_cell_history_view.nim
##
## IsoNim DOM-rendering view for the Terminal Output Cell History panel.
##
## Spec: `codetracer-specs/spec/GUI/Core-Panes/Terminal-Output-Pane.md` §§5-6.
##
## Its look is `styles/components/cell_history.styl`, on the theme tokens
## (UI design improvements, part 43), following Pixel History (D-75):
##   * a 40px title bar with `"Event <e> · Cell (<col>, <row>)"` and the
##     cell's current glyph and colours
##   * flat rows split by `border/secondary` lines, the shared hover (D-64)
##     and selected fill; a click jumps to the write's Level 2 origin
##     (`CellHistoryVM.activateEntry`), falling back to the Level 1 flush
##   * the write kind as the Design System badge (D-73), and the
##     `L1 flush` / `Origin` actions as the shared 20px secondary button.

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
  # Drawn as the terminal draws the cell (`styledSpan` in the Terminal Output
  # view): the recording's colours inline, plus the `ansi-fg-N` / `ansi-bg-N`
  # classes the light theme repaints (ansi_palette.styl, D-79). A default
  # colour is left to cell_history.styl: the terminal's text on the panel.
  let ansi = ansiClassOf(attrs)
  let box = el(r, "span",
    if ansi.len > 0: "cell-history-swatch " & ansi else: "cell-history-swatch")
  let css = cssOf(attrs)
  if css.len > 0:
    r.setAttribute(box, "style", css)
  r.setAttribute(box, "title", titleText)
  r.appendChild(box, r.createTextNode(if glyph == " ": "\u00A0" else: glyph))
  box

proc renderCellHistoryPanel*[R, N](
    r: R; vm: CellHistoryVM;
    onShowValueOrigin: proc(index: int) {.closure.} = nil): N =
  ## Generic IsoNim view for the Cell History panel (works on MockRenderer &
  ## WebRenderer). Reactively tracks `selectedCell`, `entries`, `selectedEntry`.
  mixin createElement, setAttribute, clearChildren, appendChild,
        createTextNode, setStyle, addEventListener
  # The look is all in cell_history.styl, on the theme tokens (part 43).

  let panel = el(r, "div", "cell-history-component isonim-cell-history")

  let header = el(r, "div", "cell-history-header")
  let headerLeft = el(r, "div", "cell-history-header-left")
  let cellEl = el(r, "span", "cell-history-cell")
  r.appendChild(headerLeft, cellEl)

  let liveBadge = el(r, "div", "cell-history-live-swatch")
  r.appendChild(header, headerLeft)
  r.appendChild(header, liveBadge)
  r.appendChild(panel, header)

  let emptyEl = el(r, "div", "cell-history-empty")
  r.appendChild(emptyEl, r.createTextNode(CellHistoryEmptyText))
  r.appendChild(panel, emptyEl)

  let listEl = el(r, "div", "cell-history-list")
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
      r.appendChild(meta, r.createTextNode(fgHex & " / " & bgHex))
      r.appendChild(liveBadge, meta)

  # Reactive empty hint. The panel carries the state as `data-empty` too:
  # the stylesheet collapses the list on it, not on the inline `display`, so
  # writing a style does not re-check a `:has()` (css-has-invalidation).
  createRenderEffect proc() =
    let shows = vm.showsEmptyHint()
    r.setStyle(emptyEl, "display", displayIf(shows))
    r.setAttribute(panel, "data-empty", if shows: "true" else: "false")

  # ONE MESSAGE IN AN EMPTY PANEL (D-78, part89). Until a cell is picked the
  # header would only say "No cell selected" above the centred "Click a
  # terminal cell", so the bar (and its line) is not drawn: the centred hint
  # is the panel's one message. It comes back with the cell's
  # "Event <e> · Cell (<c>, <r>)".
  createRenderEffect proc() =
    r.setStyle(header, "display", displayIf(vm.selectedCell.val.isSome))

  # Reactive entry list (filters redundant blank->blank clear/no-op rows & uses compact 2-line rhythm)
  createRenderEffect proc() =
    let entries = vm.entries.val
    let sel = vm.selectedEntry.val
    r.clearChildren(listEl)
    var hasNonBlankEntry = false
    for entry in entries:
      let beforeBlank = entry.beforeCh == 0'i32 or entry.beforeCh == int32(' ')
      let afterBlank = entry.afterCh == 0'i32 or entry.afterCh == int32(' ')
      if not (beforeBlank and afterBlank and
              entry.kind notin {cwkGraphics, cwkResize} and
              not entry.attribution.hasOrigin):
        hasNonBlankEntry = true
        break
    for i, entry in entries:
      let beforeBlank = entry.beforeCh == 0'i32 or entry.beforeCh == int32(' ')
      let afterBlank = entry.afterCh == 0'i32 or entry.afterCh == int32(' ')
      let isBlankNoop =
        beforeBlank and afterBlank and
        entry.kind notin {cwkGraphics, cwkResize} and
        not entry.attribution.hasOrigin
      if isBlankNoop and hasNonBlankEntry:
        continue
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

      r.addEventListener(row, "click", proc() =
        discard vm.activateEntry(idx))

      # Line 1: Event + subtle kind chip + Level 2/1 attribution
      let top = el(r, "div", "cell-history-entry-main")
      let evGroup = el(r, "span", "cell-history-event-group")
      let evBadge = el(r, "span", "cell-history-event")
      r.appendChild(evBadge, r.createTextNode("Event " & $entry.attribution.eventIndex))
      let kindChip = el(r, "span", "cell-history-kind-chip")
      r.appendChild(kindChip, r.createTextNode(writeKindLabel(entry.kind)))
      r.appendChild(evGroup, evBadge)
      r.appendChild(evGroup, kindChip)

      let attrEl = el(r, "span",
        if entry.attribution.hasOrigin: "cell-history-attribution"
        else: "cell-history-attribution is-flush")
      r.appendChild(attrEl, r.createTextNode(attributionSummary(entry)))

      r.appendChild(top, evGroup)
      r.appendChild(top, attrEl)
      r.appendChild(row, top)

      # Line 2: glyph before -> after swatches + file:line + inline compact actions
      let mid = el(r, "div", "cell-history-transition")
      if entry.kind == cwkGraphics and entry.graphicsLabel.len > 0:
        let gBadge = el(r, "span", "cell-history-graphics-badge")
        r.appendChild(gBadge, r.createTextNode(entry.graphicsLabel))
        r.appendChild(mid, gBadge)
      else:
        r.appendChild(mid, renderSwatch[R, N](
          r, glyphText(entry.beforeCh), entry.beforeAttr, "Before"))
        let arrow = el(r, "span", "cell-history-arrow")
        r.appendChild(arrow, r.createTextNode("→"))
        r.appendChild(mid, arrow)
        r.appendChild(mid, renderSwatch[R, N](
          r, glyphText(entry.afterCh), entry.afterAttr, "After"))
      if oFile.len > 0:
        let locSpan = el(r, "span", "cell-history-location")
        r.setAttribute(locSpan, "title", if oLine > 0: oFile & ":" & $oLine else: oFile)
        let base = originBaseName(oFile)
        let locLabel =
          if oLine > 0: base & ":" & $oLine else: base
        r.appendChild(locSpan, r.createTextNode(locLabel))
        r.appendChild(mid, locSpan)

      let actions = el(r, "div", "cell-history-actions")
      if entry.attribution.hasOrigin:
        let flushBtn = el(r, "button", "ct-button-xs-secondary cell-history-flush-btn")
        r.setAttribute(flushBtn, "type", "button")
        r.setAttribute(flushBtn, "data-cell-history-emission", $idx)
        r.setAttribute(flushBtn, "title", "Jump to Level 1 flush/emission syscall")
        r.appendChild(flushBtn, r.createTextNode("L1 flush"))
        stopClickProp[R, N](r, flushBtn, proc() =
          discard vm.activateEmissionEntry(idx))
        r.appendChild(actions, flushBtn)

      let originBtn = el(r, "button", "ct-button-xs-secondary cell-history-origin-btn")
      r.setAttribute(originBtn, "type", "button")
      r.setAttribute(originBtn, "data-cell-history-origin", $idx)
      r.setAttribute(originBtn, "title", ShowValueOriginLabel)
      r.appendChild(originBtn, r.createTextNode("Origin"))
      stopClickProp[R, N](r, originBtn, proc() =
        if not onShowValueOrigin.isNil:
          onShowValueOrigin(idx))
      r.appendChild(actions, originBtn)
      r.appendChild(mid, actions)
      r.appendChild(row, mid)

      r.appendChild(listEl, row)

  panel
