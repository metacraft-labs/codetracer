## views/isonim_cell_history_view.nim
##
## IsoNim DOM-rendering view for the Terminal Output Cell History panel.
##
## Spec: `codetracer-specs/spec/GUI/Core-Panes/Terminal-Output-Pane.md` §§5-6.
##
## Aligned 1-to-1 with CodeTracer's native side-panel design system
## (`pixel_history.styl`, `state.styl`, `design_tokens.nim`):
##   * full-bleed header strip (`colors-ui-surface-primary-tertiary`) with
##     `"Event <e> · Cell (<col>, <row>)"` + compact glyph/fg/bg swatch
##   * full-bleed flat list rows separated by `colors-ui-border-secondary`
##     hairlines with native `colors-ui-surface-primary-secondary-hover` hover
##     and subtle `colors-ui-border-action` active rail (zero boxy cards!)
##   * clickable `.cell-history-entry` rows (`CellHistoryVM.activateEntry`)
##     jumping to Level 2 Originating Call Moment (falling back to Level 1)
##   * compact `CONTROL_HEIGHT_XS` inline actions (`Jump to flush (L1)` +
##     `Show value origin`).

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

when defined(js):
  const CellHistoryCss = """
.cell-history-component {
  display: flex;
  flex-direction: column;
  height: 100%;
  width: 100%;
  min-height: 0;
  box-sizing: border-box;
  overflow: hidden;
  color: #f3f3f3;
  background: #282828;
  font-family: "SpaceGrotesk", sans-serif;
  font-size: 12.5px;
  line-height: 1.35;
}

.cell-history-component .cell-history-header {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
  padding: 6px 10px;
  flex: 0 0 auto;
  background: #303030;
  border-bottom: 1px solid #3a3a3a;
}

.cell-history-component .cell-history-header-left {
  display: flex;
  align-items: baseline;
  gap: 8px;
  min-width: 0;
  overflow: hidden;
}

.cell-history-component .cell-history-title {
  font-weight: 600;
  font-size: 12px;
  color: #f3f3f3;
  white-space: nowrap;
}

.cell-history-component .cell-history-cell {
  font-family: var(--ct-code-font, "SpaceMono"), "FiraMono", monospace;
  font-size: 11px;
  font-variant-numeric: tabular-nums;
  color: #b4b4b4;
  white-space: nowrap;
  overflow: hidden;
  text-overflow: ellipsis;
}

.cell-history-component .cell-history-live-swatch {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  flex: 0 0 auto;
}

.cell-history-component .cell-history-color-label {
  font-family: var(--ct-code-font, "SpaceMono"), "FiraMono", monospace;
  font-size: 10px;
  color: #919191;
  white-space: nowrap;
}

.cell-history-component .cell-history-empty {
  padding: 12px 10px;
  color: #919191;
  font-size: 12px;
}

.cell-history-component .cell-history-list {
  display: flex;
  flex-direction: column;
  flex: 1 1 auto;
  min-height: 0;
  overflow-y: auto;
  overflow-x: hidden;
}

.cell-history-component .cell-history-entry {
  display: flex;
  flex-direction: column;
  gap: 4px;
  width: 100%;
  padding: 5px 10px 5px 10px;
  box-sizing: border-box;
  border: 0;
  border-bottom: 1px solid #3a3a3a;
  border-left: 2px solid transparent;
  background: transparent;
  color: #f3f3f3;
  text-align: left;
  cursor: pointer;
  transition: background-color 100ms ease, border-left-color 100ms ease;
}

.cell-history-component .cell-history-entry:hover {
  background: #333333;
}

.cell-history-component .cell-history-entry.selected {
  background: #333333;
  border-left-color: #6366f1;
}

.cell-history-component .cell-history-entry-main {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
  min-width: 0;
}

.cell-history-component .cell-history-event-group {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  min-width: 0;
}

.cell-history-component .cell-history-event {
  font-family: var(--ct-code-font, "SpaceMono"), "FiraMono", monospace;
  font-size: 11px;
  font-weight: 600;
  font-variant-numeric: tabular-nums;
  color: #e2e2e2;
  white-space: nowrap;
}

.cell-history-component .cell-history-kind-chip {
  display: inline-flex;
  align-items: center;
  height: 16px;
  padding: 0 5px;
  border-radius: 3px;
  background: #242424;
  border: 1px solid #3a3a3a;
  font-family: "SpaceGrotesk", sans-serif;
  font-size: 10px;
  font-weight: 500;
  color: #b4b4b4;
  white-space: nowrap;
}

.cell-history-component .cell-history-attribution {
  font-family: var(--ct-code-font, "SpaceMono"), "FiraMono", monospace;
  font-size: 11px;
  color: #93c5fd;
  white-space: nowrap;
  overflow: hidden;
  text-overflow: ellipsis;
}

.cell-history-component .cell-history-attribution.is-flush {
  color: #b4b4b4;
}

.cell-history-component .cell-history-transition {
  display: flex;
  align-items: center;
  gap: 6px;
  min-width: 0;
}

.cell-history-component .cell-history-swatch {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  min-width: 18px;
  height: 18px;
  padding: 0 4px;
  border-radius: 2px;
  border: 1px solid #484848;
  font-family: var(--ct-code-font, "SpaceMono"), "FiraMono", monospace;
  font-size: 11px;
  line-height: 1;
  box-sizing: border-box;
}

.cell-history-component .cell-history-arrow {
  color: #727272;
  font-size: 11px;
}

.cell-history-component .cell-history-location {
  font-family: var(--ct-code-font, "SpaceMono"), "FiraMono", monospace;
  font-size: 10.5px;
  color: #919191;
  margin-left: auto;
  white-space: nowrap;
  overflow: hidden;
  text-overflow: ellipsis;
}

.cell-history-component .cell-history-graphics-badge {
  font-family: var(--ct-code-font, "SpaceMono"), "FiraMono", monospace;
  font-size: 10.5px;
  padding: 1px 6px;
  border-radius: 3px;
  background: rgba(34, 211, 238, 0.14);
  border: 1px solid rgba(34, 211, 238, 0.35);
  color: #67e8f9;
}

.cell-history-component .cell-history-actions {
  display: inline-flex;
  align-items: center;
  gap: 4px;
  margin-left: 6px;
  flex: 0 0 auto;
}

.cell-history-component .cell-history-flush-btn,
.cell-history-component .cell-history-origin-btn {
  display: inline-flex;
  align-items: center;
  height: 18px;
  padding: 0 6px;
  border-radius: 3px;
  border: 1px solid #3a3a3a;
  background: #242424;
  color: #c8c8c8;
  font-family: "SpaceGrotesk", sans-serif;
  font-size: 10px;
  font-weight: 500;
  cursor: pointer;
  white-space: nowrap;
  transition: background-color 100ms ease, border-color 100ms ease, color 100ms ease;
}

.cell-history-component .cell-history-flush-btn:hover,
.cell-history-component .cell-history-origin-btn:hover {
  background: #3a3a3a;
  border-color: #818181;
  color: #f3f3f3;
}
"""

  proc ensureCellHistoryStyles(css: cstring) {.importjs: """
    (function(css) {
      if (typeof document === 'undefined' || !document.head) return;
      var existing = document.getElementById('ct-cell-history-v2-css');
      if (existing) {
        if (existing.textContent !== css) existing.textContent = css;
        return;
      }
      var st = document.createElement('style');
      st.id = 'ct-cell-history-v2-css';
      st.textContent = css;
      document.head.appendChild(st);
    })(#)""".}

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
  let fg = colorCssOf(attrs.fg, "#f3f3f3")
  let bg = colorCssOf(attrs.bg, "#1b1b1b")
  r.setAttribute(box, "title", titleText)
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
  when defined(js):
    when N is isonim_dom.Element:
      ensureCellHistoryStyles(cstring(CellHistoryCss))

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

  # Reactive empty hint
  createRenderEffect proc() =
    r.setStyle(emptyEl, "display", displayIf(vm.showsEmptyHint()))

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
        let flushBtn = el(r, "button", "cell-history-flush-btn")
        r.setAttribute(flushBtn, "type", "button")
        r.setAttribute(flushBtn, "data-cell-history-emission", $idx)
        r.setAttribute(flushBtn, "title", "Jump to Level 1 flush/emission syscall")
        r.appendChild(flushBtn, r.createTextNode("L1 flush"))
        stopClickProp[R, N](r, flushBtn, proc() =
          discard vm.activateEmissionEntry(idx))
        r.appendChild(actions, flushBtn)

      let originBtn = el(r, "button", "cell-history-origin-btn")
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
