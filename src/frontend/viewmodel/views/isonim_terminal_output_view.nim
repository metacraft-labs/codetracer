## views/isonim_terminal_output_view.nim
##
## IsoNim DOM-rendering view for the Terminal Output panel — the desktop's
## view over ``TerminalOutputVM``, the ViewModel the terminal and GPUI
## front-ends draw too.
##
## Spec: `codetracer-specs/spec/GUI/Core-Panes/Terminal-Output-Pane.md`.
##
## ONE generic builder serves both renderers (Mock for the headless suites,
## Web for the product), so the tree a suite asserts is the tree the desktop
## mounts.
##
## Supports:
##   * 3-way header switcher: Screen | Line | Raw
##   * Live <-> Recorded mode toggle wired to TerminalOutputModel / live PTY
##   * Cell Picker (`🎯`) & click-any-cell in Screen view -> CellHistoryVM
##   * Kitty APC / Sixel DCS image placement overlays in Screen view
##   * Raw stream tokenized clickable CSI/SGR/OSC/KITTY/SIXEL pills +
##     stdout/stderr filter + synchronized Hex/ASCII view
##   * Zero `innerHTML` sinks (PLAT-52).

import std/[math, strutils, tables, unicode]
when defined(ctWasmCore):
  import isonim/web/frame_renderer
  import ./frame_mock_events
import ./field_keys

import isonim/core/[signals, computation]
import isonim/testing/mock_dom

when defined(js):
  import isonim/web/web_renderer
  import isonim/web/dom_api as isonim_dom
  import std/jsffi
  import ./list_scrubber_dom

import ../store/types
import ../viewmodels/terminal_output_vm

export signals, computation

# ---------------------------------------------------------------------------
# Pure helpers
# ---------------------------------------------------------------------------

proc displayIf(cond: bool): string =
  if cond: "block" else: "none"

proc emptyOverlayText(vm: TerminalOutputVM): string =
  if vm.initialLoad.val:
    "Loading record output..."
  else:
    "The current record does not print anything to the terminal."

proc fragmentClass*(focusRRTicks, fragRRTicks: uint64): string =
  $fragmentTense(focusRRTicks, fragRRTicks)

proc scrubberLabel*(vm: TerminalOutputVM): string =
  let n = vm.events.val.len
  let w = vm.shownWrite.val
  if n == 0:
    return "no writes"
  if w < 0:
    return "before the first write (" & $n & " writes)"
  "write " & $(w + 1) & " / " & $n & " · tick " &
    $vm.events.val[w].rrTicks &
    (if vm.scrubPreview.val >= 0: " · scrubbing" else: "")

proc rawKindSlug(k: RawTokenKind): string =
  case k
  of rtText: "text"
  of rtCsi: "csi"
  of rtSgr: "sgr"
  of rtOsc: "osc"
  of rtControl: "control"
  of rtKittyGraphics: "kitty"
  of rtSixelGraphics: "sixel"
  of rtEsc: "esc"
  of rtInvalidUtf8: "invalid"

proc rawPillColors(k: RawTokenKind): tuple[bg, fg, border: string] =
  case k
  of rtCsi: ("rgba(88,166,255,0.16)", "#79c0ff", "rgba(88,166,255,0.45)")
  of rtSgr: ("rgba(210,168,255,0.16)", "#d2a8ff", "rgba(210,168,255,0.45)")
  of rtOsc: ("rgba(63,185,80,0.16)", "#7ee787", "rgba(63,185,80,0.45)")
  of rtControl: ("rgba(210,153,34,0.16)", "#e3b341", "rgba(210,153,34,0.45)")
  of rtKittyGraphics: ("rgba(56,189,248,0.22)", "#38bdf8", "rgba(56,189,248,0.55)")
  of rtSixelGraphics: ("rgba(244,114,182,0.20)", "#f472b6", "rgba(244,114,182,0.55)")
  of rtEsc: ("rgba(139,148,158,0.18)", "#c9d1d9", "rgba(139,148,158,0.45)")
  of rtInvalidUtf8: ("rgba(248,81,73,0.22)", "#ff7b72", "rgba(248,81,73,0.6)")
  of rtText: ("transparent", "inherit", "transparent")

when defined(js):
  proc evKey(ev: isonim_dom.Event): cstring {.importjs: "(#.key || '')".}
  proc evCtrl(ev: isonim_dom.Event): bool {.importjs: "Boolean(#.ctrlKey)".}
  proc evAlt(ev: isonim_dom.Event): bool {.importjs: "Boolean(#.altKey)".}
  proc evMeta(ev: isonim_dom.Event): bool {.importjs: "Boolean(#.metaKey)".}
  proc inputValue(n: isonim_dom.Node): cstring {.importjs: "(#.value || '')".}
  proc setInputValue(n: isonim_dom.Node; v: cstring) {.importjs: "#.value = #".}
  proc stopEvent(ev: isonim_dom.Event) {.importjs: "#.preventDefault()".}
  proc stopEventProp(ev: isonim_dom.Event) {.importjs: "#.stopPropagation()".}
  proc clickColInRow(ev: isonim_dom.Event; rowEl: isonim_dom.Node;
                     totalCols: int): int {.importjs: """
    (function(ev, rowEl, totalCols) {
      if (!rowEl || totalCols <= 0) return 0;
      var target = ev.target;
      if (target && target.getAttribute) {
        var exact = target.getAttribute('data-col');
        if (exact !== null && exact !== '') {
          var parsed = parseInt(exact, 10);
          if (!isNaN(parsed)) return Math.max(0, Math.min(totalCols - 1, parsed));
        }
      }
      var rect = rowEl.getBoundingClientRect();
      if (!rect || rect.width <= 0) return 0;
      var rel = (ev.clientX - rect.left) / rect.width;
      var col = Math.floor(rel * totalCols);
      return Math.max(0, Math.min(totalCols - 1, col));
    })(#, #, #)""".}
  proc fitScreenGrid(box, grid: isonim_dom.Node) {.importjs: """
    (function(box, grid) {
      var fit = function() {
        grid.style.transform = '';
        var gw = grid.scrollWidth, gh = grid.scrollHeight;
        var bw = box.clientWidth - 10, bh = box.clientHeight - 10;
        if (!gw || !gh || bw <= 0 || bh <= 0) return;
        var s = Math.min(1.65, Math.min(bw / gw, bh / gh));
        grid.style.transformOrigin = 'top left';
        grid.style.transform = 'scale(' + s + ')';
        grid.setAttribute('data-scale', String(Math.round(s * 1000) / 1000));
      };
      if (!box.__ctGridFitObserved && typeof ResizeObserver === 'function') {
        box.__ctGridFitObserved = true;
        new ResizeObserver(function() { fit(); }).observe(box);
      }
      if (typeof requestAnimationFrame === 'function') requestAnimationFrame(fit);
      else fit();
    })(#, #)""".}
  proc wireLiveGridMouseDrag(grid: isonim_dom.Node;
                             onEvt: proc(btn, col, row: int; pressed: bool)) {.importjs: """
    (function(grid, onEvt) {
      if (grid.__ctLiveMouseWired) return;
      grid.__ctLiveMouseWired = true;
      var dragging = false;
      var lastCol = -1, lastRow = -1;
      function hitCell(ev) {
        var rect = grid.getBoundingClientRect();
        var cols = parseInt(grid.getAttribute('data-cols') || '0', 10);
        var rows = parseInt(grid.getAttribute('data-rows') || '0', 10);
        if (!rect || rect.width <= 0 || rect.height <= 0 || cols <= 0 || rows <= 0) return null;
        var col = Math.floor(((ev.clientX - rect.left) / rect.width) * cols);
        var row = Math.floor(((ev.clientY - rect.top) / rect.height) * rows);
        col = Math.max(0, Math.min(cols - 1, col));
        row = Math.max(0, Math.min(rows - 1, row));
        return { col: col, row: row };
      }
      grid.addEventListener('mousedown', function(ev) {
        if (ev.button !== 0 || (ev.ctrlKey && ev.altKey)) return;
        if (grid.getAttribute('data-write') !== 'live') return;
        var c = hitCell(ev);
        if (!c) return;
        ev.preventDefault();
        dragging = true;
        lastCol = c.col; lastRow = c.row;
        onEvt(0, c.col + 1, c.row + 1, true);
      });
      window.addEventListener('mousemove', function(ev) {
        if (!dragging) return;
        if (grid.getAttribute('data-write') !== 'live') { dragging = false; return; }
        var c = hitCell(ev);
        if (!c) return;
        if (c.col !== lastCol || c.row !== lastRow) {
          lastCol = c.col; lastRow = c.row;
          onEvt(32, c.col + 1, c.row + 1, true);
        }
      });
      window.addEventListener('mouseup', function(ev) {
        if (!dragging) return;
        dragging = false;
        var c = hitCell(ev) || { col: Math.max(0, lastCol), row: Math.max(0, lastRow) };
        onEvt(0, c.col + 1, c.row + 1, false);
      });
    })(#, #)""".}

proc keyToLiveBytes(key: string; ctrl, alt: bool): string =
  if ctrl and key.len == 1:
    let ch = key[0].toLowerAscii
    if ch >= 'a' and ch <= 'z':
      return $chr(ord(ch) - ord('a') + 1)
  case key
  of "Enter": "\r"
  of "Backspace": "\x7f"
  of "Tab": "\t"
  of "Escape": "\x1b"
  of "ArrowUp": "\x1b[A"
  of "ArrowDown": "\x1b[B"
  of "ArrowRight": "\x1b[C"
  of "ArrowLeft": "\x1b[D"
  of "Home": "\x1b[H"
  of "End": "\x1b[F"
  else:
    if key.len == 1 and not ctrl:
      (if alt: "\x1b" & key else: key)
    else:
      ""

proc stepKey*(vm: TerminalOutputVM; key: string): bool =
  if key == "Escape":
    if vm.cellPickerActive.val:
      vm.cancelCellPicker()
      return true
    return false
  case fieldKeyOf(key)
  of fkLeft:
    discard vm.stepWrite(-1)
    true
  of fkRight:
    discard vm.stepWrite(1)
    true
  else: false

proc valueOf[R, N](r: R; n: N): string =
  mixin fieldValueOf
  template headless(): string =
    when compiles(n.attributes): n.attributes.getOrDefault("value", "")
    else: fieldValueOf(r, n)
  template domOrHeadless(): string =
    when defined(js):
      when N is isonim_dom.Element: $inputValue(isonim_dom.Node(n))
      else: headless()
    else:
      headless()
  when defined(ctWasmCore):
    when N is FrameNode:
      r.inputValue(n)
    else:
      domOrHeadless()
  else:
    domOrHeadless()

proc setValue[R, N](r: R; n: N; v: string) =
  mixin setAttribute
  when defined(js):
    when N is isonim_dom.Element:
      setInputValue(isonim_dom.Node(n), cstring(v))
    else:
      r.setAttribute(n, "value", v)
  else:
    r.setAttribute(n, "value", v)

proc fitGrid[R, N](r: R; box, grid: N) =
  when defined(js):
    when N is isonim_dom.Element:
      fitScreenGrid(isonim_dom.Node(box), isonim_dom.Node(grid))

proc wireScreenKeys[R, N](r: R; node: N; vm: TerminalOutputVM) =
  mixin addEventListener
  when defined(js):
    when N is isonim_dom.Element:
      r.addEventListener(node, KeyDownEvent, proc(ev: isonim_dom.Event) =
        let k = $evKey(ev)
        if vm.paneMode.val == tmdLive:
          if not evMeta(ev):
            let bytes = keyToLiveBytes(k, evCtrl(ev), evAlt(ev))
            if bytes.len > 0 and vm.sendLiveInput(bytes):
              stopEvent(ev)
              stopEventProp(ev)
          return
        if stepKey(vm, k): stopEvent(ev))
    else:
      r.addEventListener(node, KeyDownEvent, proc(ev: MockEvent) =
        if stepKey(vm, ev.key): ev.preventDefault())
  elif N is MockNode or defined(ctWasmCore):
    r.addEventListener(node, KeyDownEvent, proc(ev: MockEvent) =
      if stepKey(vm, ev.key): ev.preventDefault())
  else:
    mixin KeyEvent, eventKey, preventDefault
    r.addEventListener(node, KeyDownEvent, proc(ev: KeyEvent(r)) =
      if stepKey(vm, eventKey(ev)): ev.preventDefault())

proc wireRowCellClick[R, N](r: R; rowNode: N; vm: TerminalOutputVM;
                            rowIdx, totalCols: int) =
  mixin addEventListener
  when defined(js):
    when N is isonim_dom.Element:
      r.addEventListener(rowNode, "click", proc(ev: isonim_dom.Event) =
        if vm.paneMode.val == tmdLive:
          return
        let col = clickColInRow(ev, isonim_dom.Node(rowNode), totalCols)
        vm.selectScreenCell(col, rowIdx))
    else:
      r.addEventListener(rowNode, "click", proc() =
        if vm.paneMode.val == tmdRecorded:
          vm.selectScreenCell(0, rowIdx))
  else:
    r.addEventListener(rowNode, "click", proc() =
      if vm.paneMode.val == tmdRecorded:
        vm.selectScreenCell(0, rowIdx))

proc wireOverlayClick[R, N](r: R; overlayNode: N; vm: TerminalOutputVM;
                            col, row: int) =
  mixin addEventListener
  when defined(js):
    when N is isonim_dom.Element:
      r.addEventListener(overlayNode, "click", proc(ev: isonim_dom.Event) =
        stopEventProp(ev)
        vm.selectScreenCell(col, row))
    else:
      r.addEventListener(overlayNode, "click", proc() =
        vm.selectScreenCell(col, row))
  else:
    r.addEventListener(overlayNode, "click", proc() =
      vm.selectScreenCell(col, row))

# ---------------------------------------------------------------------------
# The builder, generic over the renderer
# ---------------------------------------------------------------------------

proc el[R](r: R; tag, class: string): auto =
  mixin createElement, setAttribute
  result = r.createElement(tag)
  if class.len > 0:
    r.setAttribute(result, "class", class)

proc styledSpan[R](r: R; text: string; style: TermAttrs): auto =
  mixin createElement, setAttribute, appendChild, createTextNode
  result = r.createElement("span")
  let css = cssOf(style)
  if css.len > 0:
    r.setAttribute(result, "style", css)
  r.appendChild(result, r.createTextNode(text))

proc styleToolbarBtn[R, N](r: R; btn: N; active: bool) =
  mixin setStyle
  r.setStyle(btn, "font-size", "11px")
  r.setStyle(btn, "padding", "2px 8px")
  r.setStyle(btn, "border-radius", "4px")
  r.setStyle(btn, "cursor", "pointer")
  r.setStyle(btn, "border",
    if active: "1px solid rgba(88,166,255,0.85)"
    else: "1px solid rgba(255,255,255,0.16)")
  r.setStyle(btn, "background",
    if active: "rgba(88,166,255,0.22)"
    else: "rgba(255,255,255,0.04)")
  r.setStyle(btn, "color", if active: "#ffffff" else: "inherit")

proc renderScreenRows[R, N](r: R; grid: N; screen: TermScreen;
                            vm: TerminalOutputVM;
                            selectedCol, selectedRow: int) =
  mixin setAttribute, setStyle, appendChild, createTextNode, addEventListener
  r.setAttribute(grid, "data-cols", $screen.cols)
  r.setAttribute(grid, "data-rows", $screen.rows)
  for row in 0 ..< screen.rows:
    let rowNode = el(r, "div", "terminal-screen-row")
    r.setAttribute(rowNode, "data-row", $row)
    r.setStyle(rowNode, "white-space", "pre")
    r.setStyle(rowNode, "height", "1.25em")
    r.setStyle(rowNode, "position", "relative")
    var colCursor = 0
    for run in screen.screenRowRuns(row):
      let runes = toRunes(run.text)
      let runStart = colCursor
      let runEnd = colCursor + runes.len
      if row == selectedRow and selectedCol >= runStart and selectedCol < runEnd:
        let offset = selectedCol - runStart
        if offset > 0:
          let beforeSpan = styledSpan(r, $runes[0 ..< offset], run.attrs)
          r.setAttribute(beforeSpan, "data-col-start", $runStart)
          r.appendChild(rowNode, beforeSpan)
        let selSpan = styledSpan(r, $runes[offset .. offset], run.attrs)
        r.setAttribute(selSpan, "class", "terminal-cell-selected")
        r.setAttribute(selSpan, "data-col", $selectedCol)
        r.setStyle(selSpan, "outline", "2px solid #58a6ff")
        r.setStyle(selSpan, "box-shadow", "0 0 8px rgba(88,166,255,0.9)")
        r.setStyle(selSpan, "background-color", "rgba(88,166,255,0.38)")
        r.setStyle(selSpan, "border-radius", "2px")
        r.appendChild(rowNode, selSpan)
        if offset + 1 < runes.len:
          let afterSpan = styledSpan(r, $runes[offset + 1 .. ^1], run.attrs)
          r.setAttribute(afterSpan, "data-col-start", $(selectedCol + 1))
          r.appendChild(rowNode, afterSpan)
      else:
        let span = styledSpan(r, run.text, run.attrs)
        r.setAttribute(span, "data-col-start", $runStart)
        r.setAttribute(span, "data-col-end", $runEnd)
        r.appendChild(rowNode, span)
      colCursor = runEnd
    wireRowCellClick[R, N](r, rowNode, vm, row, screen.cols)
    r.appendChild(grid, rowNode)

proc renderTerminalOutputPanel*[R, N](r: R; vm: TerminalOutputVM): N =
  mixin createElement, setAttribute, clearChildren, appendChild, createTextNode, setStyle, addEventListener
  let panel = r.createElement("div")
  r.setAttribute(panel, "class",
                 "component-container terminal isonim-terminal-output")

  # -- Header toolbar: Screen | Line | Raw + Cell Picker + Live <-> Recorded --
  let toggle = el(r, "div", "terminal-view-toggle terminal-output-toolbar")
  r.setStyle(toggle, "display", "flex")
  r.setStyle(toggle, "align-items", "center")
  r.setStyle(toggle, "gap", "6px")
  r.setStyle(toggle, "padding", "4px 8px")
  r.setStyle(toggle, "border-bottom", "1px solid rgba(255,255,255,0.12)")
  r.setStyle(toggle, "flex", "0 0 auto")
  r.setStyle(toggle, "flex-wrap", "wrap")

  let screenButton = el(r, "button", "terminal-view-button")
  r.setAttribute(screenButton, "type", "button")
  r.setAttribute(screenButton, "data-view", $tvScreen)
  r.appendChild(screenButton, r.createTextNode("Screen"))

  let linesButton = el(r, "button", "terminal-view-button")
  r.setAttribute(linesButton, "type", "button")
  r.setAttribute(linesButton, "data-view", $tvLines)
  r.appendChild(linesButton, r.createTextNode("Line"))

  let rawButton = el(r, "button", "terminal-view-button")
  r.setAttribute(rawButton, "type", "button")
  r.setAttribute(rawButton, "data-view", $tvRaw)
  r.appendChild(rawButton, r.createTextNode("Raw"))

  r.addEventListener(screenButton, "click", proc() = vm.setView(tvScreen))
  r.addEventListener(linesButton, "click", proc() = vm.setView(tvLines))
  r.addEventListener(rawButton, "click", proc() = vm.setView(tvRaw))

  let pickerButton = el(r, "button", "terminal-cell-picker-button")
  r.setAttribute(pickerButton, "type", "button")
  r.setAttribute(pickerButton, "data-cell-picker", "toggle")
  r.setAttribute(pickerButton, "title", "Cell Picker: click any terminal cell to inspect Cell History")
  r.appendChild(pickerButton, r.createTextNode("🎯 Cell Picker"))
  r.addEventListener(pickerButton, "click", proc() = vm.toggleCellPicker())

  let modeSpacer = el(r, "span", "terminal-toolbar-spacer")
  r.setStyle(modeSpacer, "flex", "1 1 auto")

  let liveStatus = el(r, "span", "terminal-live-status")
  r.setStyle(liveStatus, "font-size", "11px")
  r.setStyle(liveStatus, "opacity", "0.8")
  r.setStyle(liveStatus, "color", "#e3b341")

  let modeGroup = el(r, "div", "terminal-mode-toggle")
  r.setStyle(modeGroup, "display", "inline-flex")
  r.setStyle(modeGroup, "gap", "4px")

  let liveButton = el(r, "button", "terminal-mode-button")
  r.setAttribute(liveButton, "type", "button")
  r.setAttribute(liveButton, "data-pane-mode", $tmdLive)
  r.appendChild(liveButton, r.createTextNode("Live"))
  r.addEventListener(liveButton, "click", proc() =
    discard vm.switchToLive())

  let recordedButton = el(r, "button", "terminal-mode-button")
  r.setAttribute(recordedButton, "type", "button")
  r.setAttribute(recordedButton, "data-pane-mode", $tmdRecorded)
  r.appendChild(recordedButton, r.createTextNode("Recorded"))
  r.addEventListener(recordedButton, "click", proc() =
    discard vm.switchToRecorded())

  r.appendChild(modeGroup, liveButton)
  r.appendChild(modeGroup, recordedButton)

  r.appendChild(toggle, screenButton)
  r.appendChild(toggle, linesButton)
  r.appendChild(toggle, rawButton)
  r.appendChild(toggle, pickerButton)
  r.appendChild(toggle, modeSpacer)
  r.appendChild(toggle, liveStatus)
  r.appendChild(toggle, modeGroup)
  r.appendChild(panel, toggle)

  # -- Line view --
  let pre = r.createElement("pre")
  r.appendChild(panel, pre)

  # -- Screen view (Recorded & Live) --
  let screenNode = el(r, "div", "terminal-screen")
  r.setAttribute(screenNode, "tabindex", "0")
  r.setStyle(screenNode, "flex-direction", "column")
  r.setStyle(screenNode, "flex", "1 1 auto")
  r.setStyle(screenNode, "min-height", "0")
  r.setStyle(screenNode, "height", "100%")
  r.setStyle(screenNode, "outline", "none")

  let viewport = el(r, "div", "terminal-screen-viewport")
  r.setStyle(viewport, "flex", "1 1 auto")
  r.setStyle(viewport, "overflow", "auto")
  r.setStyle(viewport, "min-height", "0")
  r.setStyle(viewport, "position", "relative")
  r.setStyle(viewport, "padding", "4px 6px")

  let gridWrap = el(r, "div", "terminal-screen-grid-wrap")
  r.setStyle(gridWrap, "position", "relative")
  r.setStyle(gridWrap, "display", "inline-block")

  let grid = el(r, "div", "terminal-screen-grid")
  r.setStyle(grid, "display", "inline-block")
  r.setStyle(grid, "white-space", "pre")
  r.setStyle(grid, "font-family", "\"SpaceMono\", monospace")
  r.setStyle(grid, "line-height", "1.25")
  r.setStyle(grid, "cursor", "pointer")
  when defined(js):
    when N is isonim_dom.Element:
      wireLiveGridMouseDrag(isonim_dom.Node(grid), proc(btn, col, row: int; pressed: bool) =
        if vm.paneMode.val == tmdLive:
          discard vm.sendLiveMouse(btn, col, row, pressed))

  let graphicsLayer = el(r, "div", "terminal-graphics-layer")
  r.setStyle(graphicsLayer, "position", "absolute")
  r.setStyle(graphicsLayer, "top", "0")
  r.setStyle(graphicsLayer, "left", "0")
  r.setStyle(graphicsLayer, "right", "0")
  r.setStyle(graphicsLayer, "bottom", "0")
  r.setStyle(graphicsLayer, "pointer-events", "none")

  r.appendChild(gridWrap, grid)
  r.appendChild(gridWrap, graphicsLayer)
  r.appendChild(viewport, gridWrap)
  r.appendChild(screenNode, viewport)

  let scrubber = el(r, "div", "terminal-scrubber")
  r.setStyle(scrubber, "flex", "0 0 auto")
  r.setStyle(scrubber, "padding", "4px 8px")
  let range = el(r, "input", "terminal-scrubber-range")
  r.setAttribute(range, "type", "range")
  r.setAttribute(range, "min", "0")
  r.setAttribute(range, "step", "1")
  r.setStyle(range, "width", "100%")
  let marks = el(r, "div", "terminal-scrubber-marks")
  r.setStyle(marks, "position", "relative")
  r.setStyle(marks, "height", "8px")
  let label = el(r, "span", "terminal-scrubber-label")
  r.setStyle(label, "opacity", "0.75")
  r.setStyle(label, "font-size", "11px")
  r.appendChild(scrubber, range)
  r.appendChild(scrubber, marks)
  r.appendChild(scrubber, label)
  r.appendChild(screenNode, scrubber)
  r.appendChild(panel, screenNode)

  r.addEventListener(range, "input", proc() =
    let v = valueOf[R, N](r, range)
    if v.len > 0:
      try: vm.scrubTo(parseInt(v)) except ValueError: discard)
  r.addEventListener(range, "change", proc() =
    let v = valueOf[R, N](r, range)
    if v.len > 0:
      try: vm.scrubTo(parseInt(v)) except ValueError: discard
    discard vm.releaseScrub())
  wireScreenKeys[R, N](r, screenNode, vm)

  # -- Raw view (§7): filter + Hex/ASCII toggle + tokenized pills / hex rows --
  let rawNode = el(r, "div", "terminal-raw")
  r.setStyle(rawNode, "flex-direction", "column")
  r.setStyle(rawNode, "flex", "1 1 auto")
  r.setStyle(rawNode, "min-height", "0")
  r.setStyle(rawNode, "overflow", "hidden")

  let rawToolbar = el(r, "div", "terminal-raw-toolbar")
  r.setStyle(rawToolbar, "display", "flex")
  r.setStyle(rawToolbar, "align-items", "center")
  r.setStyle(rawToolbar, "gap", "6px")
  r.setStyle(rawToolbar, "padding", "4px 8px")
  r.setStyle(rawToolbar, "border-bottom", "1px solid rgba(255,255,255,0.08)")
  r.setStyle(rawToolbar, "flex", "0 0 auto")

  let filterAllBtn = el(r, "button", "terminal-raw-filter-btn")
  r.setAttribute(filterAllBtn, "type", "button")
  r.setAttribute(filterAllBtn, "data-raw-filter", $rsfAll)
  r.appendChild(filterAllBtn, r.createTextNode("All"))
  r.addEventListener(filterAllBtn, "click", proc() = vm.setRawFilter(rsfAll))

  let filterOutBtn = el(r, "button", "terminal-raw-filter-btn")
  r.setAttribute(filterOutBtn, "type", "button")
  r.setAttribute(filterOutBtn, "data-raw-filter", $rsfStdout)
  r.appendChild(filterOutBtn, r.createTextNode("stdout"))
  r.addEventListener(filterOutBtn, "click", proc() = vm.setRawFilter(rsfStdout))

  let filterErrBtn = el(r, "button", "terminal-raw-filter-btn")
  r.setAttribute(filterErrBtn, "type", "button")
  r.setAttribute(filterErrBtn, "data-raw-filter", $rsfStderr)
  r.appendChild(filterErrBtn, r.createTextNode("stderr"))
  r.addEventListener(filterErrBtn, "click", proc() = vm.setRawFilter(rsfStderr))

  let hexToggleBtn = el(r, "button", "terminal-raw-hex-btn")
  r.setAttribute(hexToggleBtn, "type", "button")
  r.setAttribute(hexToggleBtn, "data-raw-hex", "toggle")
  r.appendChild(hexToggleBtn, r.createTextNode("Hex / ASCII"))
  r.addEventListener(hexToggleBtn, "click", proc() =
    vm.setRawHexMode(not vm.rawHexMode.val))

  r.appendChild(rawToolbar, filterAllBtn)
  r.appendChild(rawToolbar, filterOutBtn)
  r.appendChild(rawToolbar, filterErrBtn)
  r.appendChild(rawToolbar, hexToggleBtn)
  r.appendChild(rawNode, rawToolbar)

  let rawBody = el(r, "div", "terminal-raw-body")
  r.setStyle(rawBody, "flex", "1 1 auto")
  r.setStyle(rawBody, "min-height", "0")
  r.setStyle(rawBody, "overflow", "auto")
  r.setStyle(rawBody, "padding", "8px")
  r.setStyle(rawBody, "font-family", "\"SpaceMono\", monospace")
  r.setStyle(rawBody, "font-size", "12px")
  r.setStyle(rawBody, "line-height", "1.6")
  r.appendChild(rawNode, rawBody)
  r.appendChild(panel, rawNode)

  let overlay = el(r, "div", "empty-overlay")
  let overlayText = r.createTextNode("")
  r.appendChild(overlay, overlayText)
  r.appendChild(panel, overlay)

  # -- Toolbar & view visibility effect --
  createRenderEffect proc() =
    let offered = vm.screenOffered.val
    let view = vm.view.val
    let paneMode = vm.paneMode.val
    let pickerOn = vm.cellPickerActive.val
    let isLive = paneMode == tmdLive
    let screenShown = isLive or (offered and view == tvScreen)
    let rawShown = (not isLive) and view == tvRaw
    let lineShown = (not isLive) and (not screenShown) and (not rawShown)

    r.setStyle(toggle, "display", "flex")
    r.setStyle(screenButton, "display", displayIf(offered or isLive))
    r.setAttribute(screenButton, "class", "terminal-view-button" &
                   (if screenShown: " active" else: ""))
    r.setAttribute(linesButton, "class", "terminal-view-button" &
                   (if lineShown: " active" else: ""))
    r.setAttribute(rawButton, "class", "terminal-view-button" &
                   (if rawShown: " active" else: ""))
    styleToolbarBtn[R, N](r, screenButton, screenShown)
    styleToolbarBtn[R, N](r, linesButton, lineShown)
    styleToolbarBtn[R, N](r, rawButton, rawShown)

    r.setStyle(pickerButton, "display", displayIf(screenShown and not isLive))
    r.setAttribute(pickerButton, "class", "terminal-cell-picker-button" &
                   (if pickerOn: " active" else: ""))
    styleToolbarBtn[R, N](r, pickerButton, pickerOn)
    r.setAttribute(grid, "data-cell-picker", if pickerOn: "on" else: "off")
    r.setStyle(grid, "cursor", if pickerOn: "crosshair" else: "pointer")

    r.setAttribute(liveButton, "class", "terminal-mode-button" &
                   (if isLive: " active" else: ""))
    r.setAttribute(recordedButton, "class", "terminal-mode-button" &
                   (if not isLive: " active" else: ""))
    styleToolbarBtn[R, N](r, liveButton, isLive)
    styleToolbarBtn[R, N](r, recordedButton, not isLive)

    r.clearChildren(liveStatus)
    let msg = vm.liveStatusMessage.val
    if msg.len > 0:
      r.appendChild(liveStatus, r.createTextNode(msg))

    r.setStyle(pre, "display", displayIf(lineShown))
    r.setStyle(screenNode, "display", if screenShown: "flex" else: "none")
    r.setStyle(rawNode, "display", if rawShown: "flex" else: "none")
    r.setStyle(scrubber, "display", displayIf(not isLive))
    r.setAttribute(panel, "data-terminal-view",
                   (if isLive: "live"
                    elif screenShown: $tvScreen
                    elif rawShown: $tvRaw
                    else: $tvLines))
    r.setAttribute(panel, "data-pane-mode", $paneMode)

  createRenderEffect proc() =
    let isLive = vm.paneMode.val == tmdLive
    let empty = (not isLive) and vm.lineCount() == 0 and vm.events.val.len == 0
    r.setStyle(overlay, "display", displayIf(empty))
    r.clearChildren(overlay)
    r.appendChild(overlay, r.createTextNode(emptyOverlayText(vm)))

  # -- Line view render effect --
  createRenderEffect proc() =
    let lines = vm.lines.val
    let focus = vm.currentRRTicks.val
    r.clearChildren(pre)
    for line in lines:
      let lineNode = el(r, "div", "terminal-line")
      r.setAttribute(lineNode, "id", "terminal-line-" & $line.lineIndex)
      if line.fragments.len > 0:
        r.setAttribute(lineNode, "data-last-event-index",
                       $line.fragments[^1].eventIndex)
      for frag in line.fragments:
        let fragNode = el(r, "div", fragmentClass(focus, frag.rrTicks))
        r.setAttribute(fragNode, "data-event-index", $frag.eventIndex)
        let content = r.createElement("div")
        r.appendChild(content, styledSpan(r, frag.text, frag.style))
        r.appendChild(fragNode, content)
        r.appendChild(lineNode, fragNode)
      r.appendChild(pre, lineNode)

  # -- Screen view & scrubber & graphics overlays render effect --
  createRenderEffect proc() =
    let offered = vm.screenOffered.val
    let paneMode = vm.paneMode.val
    let isLive = paneMode == tmdLive
    let shown = isLive or (offered and vm.view.val == tvScreen)
    let n = vm.events.val.len
    let write = vm.shownWrite.val
    let selCol = vm.selectedCellCol.val
    let selRow = vm.selectedCellRow.val
    discard vm.scrubPreview.val
    discard vm.liveVersion.val
    r.clearChildren(grid)
    r.clearChildren(graphicsLayer)
    r.clearChildren(marks)
    r.clearChildren(label)
    if not shown:
      return
    if isLive:
      let liveScr =
        if not vm.liveModel.isNil: vm.liveModel.liveScreen
        else: newTermScreen()
      r.setAttribute(grid, "data-write", "live")
      renderScreenRows[R, N](r, grid, liveScr, vm, -1, -1)
      fitGrid[R, N](r, viewport, gridWrap)
      return
    if vm.screen.isNil:
      return
    let screen = vm.shownScreen()
    r.setAttribute(grid, "data-write", $write)
    renderScreenRows[R, N](r, grid, screen, vm, selCol, selRow)

    # Kitty APC / Sixel DCS graphics overlays (§5.4)
    if screen.graphics.len > 0:
      for g in screen.graphics:
        let gx = g.col
        let gy = g.row
        let card = el(r, "div", "terminal-graphics-overlay")
        r.setAttribute(card, "data-graphics-protocol", $g.protocol)
        r.setAttribute(card, "data-col", $gx)
        r.setAttribute(card, "data-row", $gy)
        r.setAttribute(card, "data-cols", $g.cols)
        r.setAttribute(card, "data-rows", $g.rows)
        r.setAttribute(card, "title", g.summary & " — click to inspect Cell History")
        let leftPct = 100.0 * float(gx) / float(max(1, screen.cols))
        let topPct = 100.0 * float(gy) / float(max(1, screen.rows))
        let widthPct = 100.0 * float(max(1, g.cols)) / float(max(1, screen.cols))
        let heightPct = 100.0 * float(max(1, g.rows)) / float(max(1, screen.rows))
        r.setStyle(card, "position", "absolute")
        r.setStyle(card, "pointer-events", "auto")
        r.setStyle(card, "cursor", "pointer")
        r.setStyle(card, "left", formatFloat(leftPct, ffDecimal, 2) & "%")
        r.setStyle(card, "top", formatFloat(topPct, ffDecimal, 2) & "%")
        r.setStyle(card, "width", formatFloat(widthPct, ffDecimal, 2) & "%")
        r.setStyle(card, "height", formatFloat(heightPct, ffDecimal, 2) & "%")
        r.setStyle(card, "border", "1.5px solid rgba(56,189,248,0.85)")
        r.setStyle(card, "background", "rgba(14,165,233,0.18)")
        r.setStyle(card, "border-radius", "4px")
        r.setStyle(card, "display", "flex")
        r.setStyle(card, "align-items", "center")
        r.setStyle(card, "justify-content", "center")
        r.setStyle(card, "font-size", "11px")
        r.setStyle(card, "color", "#e0f2fe")
        r.setStyle(card, "box-sizing", "border-box")
        r.appendChild(card, r.createTextNode(g.summary))
        wireOverlayClick[R, N](r, card, vm, gx, gy)
        r.appendChild(graphicsLayer, card)

    r.setAttribute(range, "max", $max(0, n - 1))
    setValue[R, N](r, range, $max(0, write))
    r.setAttribute(range, "value", $max(0, write))
    for m in vm.screen.marks:
      let mark = el(r, "span", "terminal-scrubber-mark")
      r.setAttribute(mark, "data-kind", $m.kind)
      r.setAttribute(mark, "data-write", $m.write)
      r.setAttribute(mark, "title", markTitle(m.kind) & " (write " &
                     $(m.write + 1) & ")")
      r.setStyle(mark, "left",
                 formatFloat(100.0 * fractionOfWrite(n, m.write), ffDecimal,
                             3) & "%")
      r.setStyle(mark, "position", "absolute")
      r.setStyle(mark, "width", "3px")
      r.setStyle(mark, "height", "8px")
      r.setStyle(mark, "background-color",
                 case m.kind
                 of smClear: "rgb(187,187,0)"
                 of smAltEnter: "rgb(0,187,187)"
                 of smAltLeave: "rgb(0,187,0)"
                 of smResize: "rgb(187,120,255)")
      r.appendChild(marks, mark)
    r.appendChild(label, r.createTextNode(scrubberLabel(vm)))
    fitGrid[R, N](r, viewport, gridWrap)

  # -- Raw view render effect (§7) --
  createRenderEffect proc() =
    let rawShown = vm.paneMode.val == tmdRecorded and vm.view.val == tvRaw
    let filt = vm.rawFilter.val
    let hexMode = vm.rawHexMode.val
    let focus = vm.currentRRTicks.val
    discard vm.events.val
    styleToolbarBtn[R, N](r, filterAllBtn, filt == rsfAll)
    styleToolbarBtn[R, N](r, filterOutBtn, filt == rsfStdout)
    styleToolbarBtn[R, N](r, filterErrBtn, filt == rsfStderr)
    styleToolbarBtn[R, N](r, hexToggleBtn, hexMode)
    r.clearChildren(rawBody)
    if not rawShown:
      return
    if hexMode:
      let rows = vm.rawHexRows()
      for hrow in rows:
        let evIdx = hrow.eventIndex
        let rowEl = el(r, "div", "terminal-raw-hex-row " &
                       fragmentClass(focus, hrow.rrTicks))
        r.setAttribute(rowEl, "data-event-index", $evIdx)
        r.setAttribute(rowEl, "data-stream", if hrow.stdout: "stdout" else: "stderr")
        r.setStyle(rowEl, "display", "flex")
        r.setStyle(rowEl, "gap", "10px")
        r.setStyle(rowEl, "cursor", "pointer")
        r.setStyle(rowEl, "white-space", "pre")
        r.addEventListener(rowEl, "click", proc() = vm.jumpToEvent(evIdx))
        let offEl = el(r, "span", "terminal-raw-hex-offset")
        r.setStyle(offEl, "opacity", "0.6")
        r.appendChild(offEl, r.createTextNode(
          (if hrow.stdout: "out " else: "err ") &
          "0x" & toHex(hrow.byteOffset, 4).toLowerAscii))
        let hexEl = el(r, "span", "terminal-raw-hex-bytes")
        r.setStyle(hexEl, "color", if hrow.hasEscape: "#79c0ff" else: "inherit")
        r.appendChild(hexEl, r.createTextNode(hrow.hexText))
        let ascEl = el(r, "span", "terminal-raw-hex-ascii")
        r.setStyle(ascEl, "opacity", "0.85")
        r.appendChild(ascEl, r.createTextNode("|" & hrow.asciiText & "|"))
        r.appendChild(rowEl, offEl)
        r.appendChild(rowEl, hexEl)
        r.appendChild(rowEl, ascEl)
        r.appendChild(rawBody, rowEl)
    else:
      let tokens = vm.rawTokens()
      let streamWrap = el(r, "div", "terminal-raw-stream")
      r.setStyle(streamWrap, "display", "flex")
      r.setStyle(streamWrap, "flex-wrap", "wrap")
      r.setStyle(streamWrap, "align-items", "center")
      r.setStyle(streamWrap, "gap", "3px")
      for i, tok in tokens:
        let tokIdx = i
        let tense = $rawTokenTense(focus, tok)
        if tok.kind == rtText:
          let sp = el(r, "span", "terminal-raw-text " & tense)
          r.setAttribute(sp, "data-raw-token-index", $tokIdx)
          r.setAttribute(sp, "data-event-index", $tok.eventIndex)
          r.setStyle(sp, "white-space", "pre-wrap")
          r.setStyle(sp, "cursor", "pointer")
          r.addEventListener(sp, "click", proc() = discard vm.clickRawToken(tokIdx))
          r.appendChild(sp, r.createTextNode(tok.pill))
          r.appendChild(streamWrap, sp)
        else:
          let colors = rawPillColors(tok.kind)
          let pill = el(r, "button", "terminal-raw-pill " & tense)
          r.setAttribute(pill, "type", "button")
          r.setAttribute(pill, "data-raw-kind", rawKindSlug(tok.kind))
          r.setAttribute(pill, "data-raw-token-index", $tokIdx)
          r.setAttribute(pill, "data-event-index", $tok.eventIndex)
          r.setAttribute(pill, "title",
            "Event " & $tok.eventIndex & " · offset " & $tok.byteOffset &
            " (" & $tok.byteLen & "B) — click to jump")
          r.setStyle(pill, "display", "inline-flex")
          r.setStyle(pill, "align-items", "center")
          r.setStyle(pill, "gap", "4px")
          r.setStyle(pill, "padding", "1px 5px")
          r.setStyle(pill, "border-radius", "3px")
          r.setStyle(pill, "font-family", "\"SpaceMono\", monospace")
          r.setStyle(pill, "font-size", "11px")
          r.setStyle(pill, "cursor", "pointer")
          r.setStyle(pill, "background", colors.bg)
          r.setStyle(pill, "color", colors.fg)
          r.setStyle(pill, "border", "1px solid " & colors.border)
          if tok.sgrSwatchHex.len > 0:
            let dot = el(r, "span", "terminal-raw-sgr-swatch")
            r.setStyle(dot, "display", "inline-block")
            r.setStyle(dot, "width", "8px")
            r.setStyle(dot, "height", "8px")
            r.setStyle(dot, "border-radius", "50%")
            r.setStyle(dot, "background", tok.sgrSwatchHex)
            r.setStyle(dot, "border", "1px solid rgba(255,255,255,0.4)")
            r.appendChild(pill, dot)
          r.appendChild(pill, r.createTextNode(tok.pill))
          r.addEventListener(pill, "click", proc() = discard vm.clickRawToken(tokIdx))
          r.appendChild(streamWrap, pill)
      r.appendChild(rawBody, streamWrap)

  panel

# ---------------------------------------------------------------------------
# The browser's half
# ---------------------------------------------------------------------------

when defined(js):
  proc terminalPreOf(panel: JsObject): JsObject {.importjs:
    "(#.querySelector(':scope > pre') || null)".}
  proc setStyles(el: JsObject; name, value: cstring) {.importjs:
    "#.style.setProperty(#, #)".}
  proc firstLineHeight(el: JsObject): float {.importjs:
    "(function(e){const l=e.querySelector('.terminal-line');return l ? l.getBoundingClientRect().height : 0;})(#)".}
  proc scrollTopOf(el: JsObject): float {.importjs: "#.scrollTop".}
  proc clientHeightOf(el: JsObject): float {.importjs: "#.clientHeight".}
  proc onScrollOrResize(el: JsObject; cb: proc()) {.importjs: """
    (function(e, cb) {
      e.addEventListener('scroll', function() { cb(); }, {passive: true});
      if (typeof ResizeObserver === 'function')
        new ResizeObserver(function() { cb(); }).observe(e);
    })(#, #)""".}

  const FallbackLineHeightPx = 18.0
  const
    LinesAboveProperty = cstring"--ct-terminal-lines-above"
    LinesBelowProperty = cstring"--ct-terminal-lines-below"

  proc decorateTerminalOutput*(panel: isonim_dom.Element;
                               vm: TerminalOutputVM) =
    let p = cast[JsObject](panel)
    let pre = terminalPreOf(p)
    if pre.isNil:
      return
    setStyles(p, "display", "flex")
    setStyles(p, "flex-direction", "column")
    setStyles(pre, "flex", "1 1 auto")
    setStyles(pre, "min-height", "0")
    setStyles(pre, "overflow-y", "auto")
    proc lineHeight(): float =
      let h = firstLineHeight(pre)
      if h > 0.0: h else: FallbackLineHeightPx
    discard attachListScrubber(pre, p,
      total = proc(): int = vm.lineCount(),
      current = proc(): int = vm.currentLine(),
      rowHeight = lineHeight,
      paneId = "terminalOutput")
    createEffect proc() =
      let held = vm.lines.val.len
      let start = vm.linesStart.val
      let total = vm.lineCount()
      let h = lineHeight()
      if vm.windowed:
        setStyles(pre, LinesAboveProperty, cstring($(float(start) * h) & "px"))
        setStyles(pre, LinesBelowProperty,
                  cstring($(float(max(0, total - start - held)) * h) & "px"))
      else:
        setStyles(pre, LinesAboveProperty, "0px")
        setStyles(pre, LinesBelowProperty, "0px")
    discard attachHorizontalScrubber(pre, p, paneId = "terminalOutput",
                                     verticalTrack = true)

  proc mountIsoNimTerminalOutput*(container: isonim_dom.Element;
                                  vm: TerminalOutputVM) =
    let r = WebRenderer()
    let panel = renderTerminalOutputPanel[WebRenderer, isonim_dom.Element](r, vm)
    isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(panel))
    decorateTerminalOutput(panel, vm)
    let pre = terminalPreOf(cast[JsObject](panel))
    if pre.isNil:
      return
    proc report() =
      let fh = firstLineHeight(pre)
      let h = if fh > 0.0: fh else: FallbackLineHeightPx
      let height = clientHeightOf(pre)
      vm.setViewport(Viewport(
        rows: (if height <= 0.0: 0 else: int(ceil(height / h))),
        firstRow: int(floor(scrollTopOf(pre) / h))))
    onScrollOrResize(pre, report)
    report()
