## Unified Production In-Editor Omniscience Renderer (Monaco + SharedEditor).
##
## Renders ALL Omniscience modes directly inside EITHER:
##   - `ebkMonaco`:       Production Monaco editor (`monaco.editor.create`)
##   - `ebkSharedEditor`: Production in-house `SharedEditor` (`editor_surface.sharedSurfaceIn`
##                        behind `shared_editor_facade.facadeOf`)
##
## Zero duplicated look-alike UI: every value chip is built by production
## `renderFlowVariableChip` (`isonim_flow_inline_view.nim` + `omniscience.styl`),
## every loop header uses production `renderFlowLoopControl` + `noUiSlider`
## (`flow_loop_slider.nim`), and every inserted `ViewZone` continues the editor's
## indentation guides via `continuationIndentLevels` (`flow_layout.nim`).
##
## Supported modes (Parallel Columns + Legends retired):
##   1. `odmDefault`      — Shipped default Omniscience (right-of-line `.ct-omni-value`
##                          chips + shipped `noUiSlider` loop control).
##   2. `odmMultiline`    — 1 variable per separate sub-line (rightmost on top ->
##                          leftmost on bottom), SVG T-cap from middle of first
##                          letter + wider-spaced dimmer dashed stem, 80ch max width
##                          so 64-hex hashes never truncate, unbroken indent guides.
##   3. `odmInline`       — Token-level `after` `injectedText` inlays matching the
##                          shipped `.ct-omni-value` recessed chip style.
##   4. `odmLoopTimeline` — Zoomable Loop-Iteration Timeline: shipped `renderFlowLoopControl`
##                          + always-visible `Fit` (= focus) + hover-only zoom % control
##                          + shipped `noUiSlider` spanning the columns (no fake
##                          "Batch 0" headers; loop variable renders naturally on the
##                          `for` line below the slider; slider-driven column scrolling
##                          with no bottom scrollbar; live `OmniscienceViewportProtocol`
##                          pixel-budget negotiation & P0/P1/P2 priority queue).

when not defined(js):
  {.error: "flow_display_modes_editor.nim requires the JS backend".}

import std/[algorithm, dom, jsffi, math, strformat, strutils, tables]
import isonim/viewmodel
import isonim/web/web_renderer
import isonim/web/dom_api as isonim_dom

import ../lib/[monaco_appearance, monaco_lib]
import ../stories/flow_display_modes_stories
import ../view_vocabulary/editor_replay_classes
import ../viewmodel/store/replay_data_store
from ../viewmodel/viewmodels/diff_document import editorLanguageForPath
import ../viewmodel/viewmodels/[editor_gutter_lanes, editor_vm, flow_layout,
                                omniscience_viewport_protocol]
import ../viewmodel/views/[isonim_editor_view, isonim_flow_inline_view]
import ./[editor_surface, flow_loop_slider, review_diff_editor, shared_editor,
          shared_editor_facade]

type
  EditorBackendKind* = enum
    ebkMonaco
    ebkSharedEditor

  OmniscienceDisplayMode* = enum
    odmDefault
    odmMultiline
    odmInline
    odmLoopTimeline

  FlowMonacoHooks* = object
    whenMonacoLoaded*: proc(onReady: proc())
    whenFontsLoaded*: proc(fontSize: int; family: cstring; onReady: proc())
    storyAppTheme*: proc(): string
    setMonacoTheme*: proc(name: cstring)
    afterNextFrame*: proc(f: proc())
    nextScope*: proc(): int

  TruncatedValueMeta = object
    name: string
    fullValue: string
    tooltip: string

  FlowZoneSpec = object
    afterLine: int
    isLoopHeader: bool
    heightPx: int
    domNode: dom.Node

# ---------------------------------------------------------------------------
# Editor JS FFI helpers (identical API across Monaco & SharedEditor facade)
# ---------------------------------------------------------------------------

proc fdmCreateEditor(host: isonim_dom.Element; options: JsObject): MonacoEditor
  {.importjs: "monaco.editor.create(#, #)".}

proc fdmDisposeEditor(editor: MonacoEditor)
  {.importjs: "(function(e){ if (e && typeof e.dispose === 'function') e.dispose(); })(#)".}

proc fdmSetModelTabSize(editor: MonacoEditor; tabSize: int) {.importjs: """
  (function(e, ts) {
    if (!e || typeof e.getModel !== 'function') return;
    var m = e.getModel();
    if (m && typeof m.updateOptions === 'function') {
      m.updateOptions({ tabSize: ts, insertSpaces: true });
    }
  })(#, #)
""".}

proc fdmGetOffsetForColumn(editor: MonacoEditor; line, col: int): float {.importjs: """
  (function(e, ln, col) {
    if (!e || typeof e.getOffsetForColumn !== 'function') return 0;
    var model = e.getModel && e.getModel();
    if (!model) return 0;
    var maxLine = model.getLineCount();
    if (ln < 1 || ln > maxLine) return 0;
    var maxCol = model.getLineMaxColumn(ln);
    var safeCol = col < 1 ? 1 : (col > maxCol ? maxCol : col);
    return Number(e.getOffsetForColumn(ln, safeCol)) || 0;
  })(#, #, #)
""".}

proc fdmBatchReplaceViewZones(editor: MonacoEditor;
                              oldIds: seq[int];
                              afterLines: seq[int];
                              heights: seq[int];
                              nodes: seq[dom.Node]): seq[int] {.importjs: """
  (function(editor, oldIds, afterLines, heights, nodes) {
    var added = [];
    if (!editor || typeof editor.changeViewZones !== 'function') return added;
    editor.changeViewZones(function(accessor) {
      if (oldIds) {
        for (var i = 0; i < oldIds.length; i++) {
          if (oldIds[i] !== null && oldIds[i] !== undefined) {
            accessor.removeZone(oldIds[i]);
          }
        }
      }
      if (nodes) {
        for (var j = 0; j < nodes.length; j++) {
          var marginNode = document.createElement('div');
          marginNode.className = 'ct-flow-margin-zone';
          var id = accessor.addZone({
            afterLineNumber: afterLines[j],
            heightInPx: heights[j],
            domNode: nodes[j],
            marginDomNode: marginNode,
            suppressMouseDown: true
          });
          added.push(id);
        }
      }
    });
    return added;
  })(#, #, #, #, #)
""".}

proc fdmRemoveAllViewZones(editor: MonacoEditor; oldIds: seq[int]) {.importjs: """
  (function(editor, oldIds) {
    if (!editor || !oldIds || oldIds.length === 0) return;
    if (typeof editor.changeViewZones !== 'function') return;
    editor.changeViewZones(function(accessor) {
      for (var i = 0; i < oldIds.length; i++) {
        if (oldIds[i] !== null && oldIds[i] !== undefined) {
          accessor.removeZone(oldIds[i]);
        }
      }
    });
  })(#, #)
""".}

proc fdmOnDidLayoutChange(editor: MonacoEditor; cb: proc()): JsObject {.importjs: """
  (function(e, cb) {
    if (!e || typeof e.onDidLayoutChange !== 'function') return null;
    return e.onDidLayoutChange(function() { cb(); });
  })(#, #)
""".}

proc fdmDisposeHandle(h: JsObject) {.importjs: """
  (function(h) { if (h && typeof h.dispose === 'function') h.dispose(); })(#)
""".}

proc fdmObserveTheme(cb: proc()): JsObject {.importjs: """
  (function(cb) {
    if (typeof MutationObserver === 'undefined') return null;
    var obs = new MutationObserver(function(muts) {
      for (var i = 0; i < muts.length; i++) {
        if (muts[i].attributeName === 'data-codetracer-theme') {
          cb();
          break;
        }
      }
    });
    obs.observe(document.documentElement, { attributes: true, attributeFilter: ['data-codetracer-theme'] });
    return { dispose: function() { obs.disconnect(); } };
  })(#)
""".}

proc fdmSetTimeout(cb: proc(); ms: int): int {.importjs: "setTimeout(#, #)".}
proc fdmClearTimeout(id: int) {.importjs: "clearTimeout(#)".}

proc fdmIsLightTheme(): bool {.importjs: """
  (document.documentElement.dataset.codetracerTheme === 'light')
""".}

proc fdmCreateEl(tag, className: string): dom.Element =
  result = dom.document.createElement(cstring(tag))
  if className.len > 0:
    result.setAttribute(cstring"class", cstring(className))

proc fdmCreateSvgElRaw(tag: cstring): dom.Element {.importjs: """
  document.createElementNS('http://www.w3.org/2000/svg', #)
""".}

proc fdmCreateSvgEl(tag: string): dom.Element =
  fdmCreateSvgElRaw(cstring(tag))

proc fdmText(el: dom.Node; text: string) =
  el.appendChild(dom.document.createTextNode(cstring(text)))

proc fdmSetStyleRaw(el: dom.Element; prop, value: cstring) {.importjs: """
  (function(el, p, v) { if (el && el.style) el.style[p] = v; })(#, #, #)
""".}

proc fdmSetStyle(el: dom.Element; prop, value: string) =
  fdmSetStyleRaw(el, cstring(prop), cstring(value))

proc fdmBindClick(el: dom.Node; cb: proc()) {.importjs: """
  (function(el, cb) {
    if (!el) return;
    el.addEventListener('mousedown', function(e) {
      e.preventDefault();
      e.stopPropagation();
    });
    el.addEventListener('click', function(e) {
      e.preventDefault();
      e.stopPropagation();
      cb();
    });
  })(#, #)
""".}

proc fdmBindInlinePopoverClick(host: dom.Node;
                               onHit: proc(key: cstring; x, y: float)) {.importjs: """
  (function(host, cb) {
    if (!host) return;
    host.addEventListener('mousedown', function(e) {
      var target = e.target;
      if (!target || !target.closest) return;
      var el = target.closest('.ct-flow-inline-truncated');
      if (!el) return;
      var classes = (el.className || '').split(/\s+/);
      for (var i = 0; i < classes.length; i++) {
        if (classes[i].indexOf('ct-flow-inlay-pop-') === 0) {
          e.preventDefault();
          e.stopPropagation();
          var r = el.getBoundingClientRect();
          cb(classes[i], r.left, r.bottom + 6);
          return;
        }
      }
    }, true);
  })(#, #)
""".}

proc fdmBindHoverAndFocus(
    trackEl: dom.Element;
    onMove: proc(localX, clientX, clientY: float);
    onLeave: proc();
    onClick: proc()) {.importjs: """
  (function(el, onMove, onLeave, onClick) {
    if (!el) return;
    el.addEventListener('mousemove', function(e) {
      var rect = el.getBoundingClientRect();
      onMove(e.clientX - rect.left, e.clientX, e.clientY);
    });
    el.addEventListener('mouseleave', function() {
      onLeave();
    });
    el.addEventListener('mousedown', function(e) {
      e.preventDefault();
      e.stopPropagation();
    });
    el.addEventListener('click', function(e) {
      e.preventDefault();
      e.stopPropagation();
      onClick();
    });
  })(#, #, #, #)
""".}

proc fdmBindZoomWheel(
    scrollEl: dom.Element;
    onZoomWheel: proc(deltaY: float)) {.importjs: """
  (function(el, onZoomWheel) {
    if (!el) return;
    el.addEventListener('wheel', function(e) {
      if (e.ctrlKey || e.metaKey || e.altKey) {
        e.preventDefault();
        e.stopPropagation();
        onZoomWheel(e.deltaY);
      }
    }, { passive: false });
  })(#, #)
""".}

proc fdmBindZoomScrubber(
    el: dom.Element;
    onScrubStart: proc();
    onScrubMove: proc(dx: float);
    onScrubEnd: proc(dx: float);
    onClickEdit: proc()) {.importjs: """
  (function(el, onStartCb, onMoveCb, onEndCb, onClickEdit) {
    if (!el) return;
    el.addEventListener('mousedown', function(e) {
      if (e.button !== 0) return;
      e.preventDefault();
      e.stopPropagation();
      var startX = e.clientX;
      var dragged = false;
      function onMove(ev) {
        var dx = ev.clientX - startX;
        if (!dragged && Math.abs(dx) > 3) {
          dragged = true;
          document.body.style.cursor = 'ew-resize';
          onStartCb();
        }
        if (dragged) {
          ev.preventDefault();
          onMoveCb(dx);
        }
      }
      function onUp(ev) {
        window.removeEventListener('mousemove', onMove);
        window.removeEventListener('mouseup', onUp);
        document.body.style.cursor = '';
        if (dragged) {
          onEndCb(ev.clientX - startX);
        } else {
          onClickEdit();
        }
      }
      window.addEventListener('mousemove', onMove);
      window.addEventListener('mouseup', onUp);
    });
  })(#, #, #, #, #)
""".}

proc fdmBindZoomInput(
    inputEl: dom.Element;
    onCommit: proc(val: cstring);
    onCancel: proc()) {.importjs: """
  (function(inp, onCommit, onCancel) {
    if (!inp) return;
    var done = false;
    function commit() {
      if (done) return;
      done = true;
      onCommit(inp.value || '');
    }
    function cancel() {
      if (done) return;
      done = true;
      onCancel();
    }
    inp.addEventListener('mousedown', function(e) { e.stopPropagation(); });
    inp.addEventListener('keydown', function(e) {
      e.stopPropagation();
      if (e.key === 'Enter') { e.preventDefault(); commit(); }
      else if (e.key === 'Escape') { e.preventDefault(); cancel(); }
    });
    inp.addEventListener('blur', function() { commit(); });
    setTimeout(function() {
      try { inp.focus(); inp.select(); } catch (err) {}
    }, 0);
  })(#, #, #)
""".}

proc fdmApplyScrollLeftAll(surfaceRoot: dom.Node; scrollLeft: float) {.importjs: """
  (function(root, sl) {
    if (!root) return;
    var all = root.querySelectorAll('.ct-flow-loop-table-scroll');
    for (var i = 0; i < all.length; i++) {
      all[i].scrollLeft = sl;
    }
  })(#, #)
""".}

proc fdmPositionFloating(el: dom.Element; surfaceRoot: dom.Element;
                         clientX, clientY: float) {.importjs: """
  (function(el, root, cx, cy) {
    if (!el || !root) return;
    var rr = root.getBoundingClientRect();
    var x = cx - rr.left + 12;
    var y = cy - rr.top + 12;
    var ew = el.offsetWidth || 260;
    var eh = el.offsetHeight || 96;
    if (x + ew > rr.width - 8) x = Math.max(8, cx - rr.left - ew - 12);
    if (y + eh > rr.height - 8) y = Math.max(8, cy - rr.top - eh - 12);
    if (x < 8) x = 8;
    if (y < 8) y = 8;
    el.style.left = Math.round(x) + 'px';
    el.style.top = Math.round(y) + 'px';
  })(#, #, #, #)
""".}

proc fdmClearElement(el: dom.Node) {.importjs: "(function(el){ if (el) el.innerHTML = ''; })(#)".}
proc fdmAddClass(el: dom.Element; cls: cstring) {.importjs: "(function(el, c){ if (el) el.classList.add(c); })(#, #)".}
proc fdmRemoveClass(el: dom.Element; cls: cstring) {.importjs: "(function(el, c){ if (el) el.classList.remove(c); })(#, #)".}

proc fdmCopyToClipboard(text: cstring) {.importjs: """
  (function(t) {
    try { if (navigator.clipboard && navigator.clipboard.writeText) navigator.clipboard.writeText(t); } catch (e) {}
  })(#)
""".}

proc fdmMeasureEditorWidth(host: dom.Element): float {.importjs: """
  (function(el) { return el ? (el.getBoundingClientRect().width || 0) : 0; })(#)
""".}

proc fdmGetVerticalScrollbarWidth(editor: MonacoEditor): int {.importjs: """
  (function(e) {
    var info = e && typeof e.getLayoutInfo === 'function' ? e.getLayoutInfo() : null;
    return info ? (info.verticalScrollbarWidth | 0) : 14;
  })(#)
""".}

proc fdmStopMouseDown(el: dom.Node) {.importjs: """
  (function(el) {
    if (!el) return;
    el.addEventListener('mousedown', function(e) { e.stopPropagation(); });
  })(#)
""".}

# ---------------------------------------------------------------------------
# Non-fragile continuous indentation guides inside inserted ViewZones
# ---------------------------------------------------------------------------

proc appendIndentGuidesToZone*(editor: MonacoEditor;
                               zoneEl: dom.Element;
                               afterLine: int;
                               sourceLines: openArray[string];
                               tabSize: int = 2;
                               fontSize: int = DefaultEditorFontSize) =
  ## Paint unbroken vertical indentation guides through an inserted ViewZone
  ## between `afterLine` and `afterLine + 1`, matching Monaco's and SharedEditor's
  ## exact monospace indent-stop column spacing (`lvl * tabSize * charWidthPx`)
  ## so guides never shift or return `-1` for off-screen/unlaid lines.
  let lineAbove =
    if afterLine >= 1 and afterLine <= sourceLines.len: sourceLines[afterLine - 1]
    else: ""
  let lineBelow =
    if afterLine + 1 >= 1 and afterLine + 1 <= sourceLines.len: sourceLines[afterLine]
    else: ""
  let levels = continuationIndentLevels(lineAbove, lineBelow, tabSize)
  if levels <= 0:
    return
  let cw = editor.reviewCharWidthPx(fontSize)
  for lvl in 0 ..< levels:
    let xPx = float(lvl * tabSize) * cw
    let guide = fdmCreateEl("div", "ct-omni-indent-guide")
    fdmSetStyle(guide, "left", fmt"{xPx:.3f}px")
    zoneEl.appendChild(guide)

# ---------------------------------------------------------------------------
# Shared SVG T-cap + wider-spaced dimmer dashed connectors
# (Used identically in Multiline AND Zoomable Loop Timeline!)
# ---------------------------------------------------------------------------

proc buildVerticalTConnectorSvg(xPx: float; topY, bottomY: float;
                                varName: string; rowIndex: int): dom.Element =
  ## Crisp SVG vertical connector with subtle T-cap centered under the middle
  ## of the first letter (`xPx`), dropping straight down to `bottomY`.
  let h = max(4.0, bottomY - topY)
  let svg = fdmCreateSvgEl("svg")
  svg.setAttribute(cstring"class", cstring"ct-omni-connector-svg")
  svg.setAttribute(cstring"aria-hidden", cstring"true")
  svg.setAttribute(cstring"data-connector-var", cstring(varName))
  svg.setAttribute(cstring"data-connector-row", cstring($rowIndex))
  fdmSetStyle(svg, "left", fmt"{xPx - 5.0:.1f}px")
  fdmSetStyle(svg, "top", fmt"{topY:.1f}px")
  svg.setAttribute(cstring"width", cstring"10")
  svg.setAttribute(cstring"height", cstring($int(ceil(h + 2.0))))

  # Subtle T-cap directly below the first letter
  let cap = fdmCreateSvgEl("line")
  cap.setAttribute(cstring"class", cstring"ct-omni-connector-cap")
  cap.setAttribute(cstring"x1", cstring"2")
  cap.setAttribute(cstring"y1", cstring"1")
  cap.setAttribute(cstring"x2", cstring"8")
  cap.setAttribute(cstring"y2", cstring"1")
  svg.appendChild(cap)

  # Dimmer wider-spaced dashed vertical drop
  let stem = fdmCreateSvgEl("line")
  stem.setAttribute(cstring"class", cstring"ct-omni-connector-path")
  stem.setAttribute(cstring"x1", cstring"5")
  stem.setAttribute(cstring"y1", cstring"3")
  stem.setAttribute(cstring"x2", cstring"5")
  stem.setAttribute(cstring"y2", cstring(fmt"{h:.1f}"))
  svg.appendChild(stem)
  svg

proc buildElbowTConnectorSvg(stemX, endX, topY, turnY: float;
                             varName: string; rowIndex: int): dom.Element =
  ## Identical T-cap + wider-spaced dimmer dashed L-shaped connector for
  ## Zoomable Loop Timeline multi-variable rows: drops straight from the middle
  ## of the first letter (`stemX`), rounds gently at `turnY`, and runs right
  ## to `endX` (the right-aligned variable label before the columns).
  let w = max(8.0, endX - stemX)
  let h = max(6.0, turnY - topY)
  let r = min(4.5, min(w * 0.4, h * 0.4))
  let svg = fdmCreateSvgEl("svg")
  svg.setAttribute(cstring"class", cstring"ct-omni-connector-svg")
  svg.setAttribute(cstring"aria-hidden", cstring"true")
  svg.setAttribute(cstring"data-connector-var", cstring(varName))
  svg.setAttribute(cstring"data-connector-row", cstring($rowIndex))
  fdmSetStyle(svg, "left", fmt"{stemX - 5.0:.1f}px")
  fdmSetStyle(svg, "top", fmt"{topY:.1f}px")
  svg.setAttribute(cstring"width", cstring($int(ceil(w + 8.0))))
  svg.setAttribute(cstring"height", cstring($int(ceil(h + 4.0))))

  let cap = fdmCreateSvgEl("line")
  cap.setAttribute(cstring"class", cstring"ct-omni-connector-cap")
  cap.setAttribute(cstring"x1", cstring"2")
  cap.setAttribute(cstring"y1", cstring"1")
  cap.setAttribute(cstring"x2", cstring"8")
  cap.setAttribute(cstring"y2", cstring"1")
  svg.appendChild(cap)

  let path = fdmCreateSvgEl("path")
  path.setAttribute(cstring"class", cstring"ct-omni-connector-path")
  let sx = 5.0
  let ex = 5.0 + w
  let d = fmt"M {sx:.1f} 3 L {sx:.1f} {h - r:.1f} Q {sx:.1f} {h:.1f} {sx + r:.1f} {h:.1f} L {ex:.1f} {h:.1f}"
  path.setAttribute(cstring"d", cstring(d))
  svg.appendChild(path)
  svg

# ---------------------------------------------------------------------------
# Color & gradient helpers for pixel-budgeted compressed strips
# ---------------------------------------------------------------------------

proc bucketStripGradient(buckets: seq[OmnisciencePixelBucket];
                         isLight: bool): string =
  ## Render a compressed `ttContinuous` strip directly from the `W` negotiated
  ## `OmnisciencePixelBucket` entries delivered by `OmniscienceViewportProtocol`.
  if buckets.len == 0:
    return "transparent"
  let n = buckets.len
  var stops: seq[string] = @[]
  for i, b in buckets:
    let p0 = (float(i) * 100.0) / float(n)
    let p1 = (float(i + 1) * 100.0) / float(n)
    let color =
      if isLight:
        case b.branchState
        of tbsWarning:
          if b.anyChanged: "rgba(217, 119, 6, 0.78)" else: "rgba(217, 119, 6, 0.56)"
        of tbsNotTaken:
          "rgba(100, 116, 139, 0.24)"
        of tbsTaken:
          if b.anyChanged: "rgba(37, 99, 235, 0.68)"
          elif (i mod 2) == 0: "rgba(13, 148, 136, 0.52)"
          else: "rgba(13, 148, 136, 0.36)"
        of tbsNeutral:
          if (i mod 2) == 0: "rgba(71, 85, 105, 0.36)" else: "rgba(71, 85, 105, 0.24)"
      else:
        case b.branchState
        of tbsWarning:
          if b.anyChanged: "rgba(245, 158, 11, 0.78)" else: "rgba(245, 158, 11, 0.55)"
        of tbsNotTaken:
          "rgba(148, 163, 184, 0.20)"
        of tbsTaken:
          if b.anyChanged: "rgba(96, 165, 250, 0.72)"
          elif (i mod 2) == 0: "rgba(45, 212, 191, 0.52)"
          else: "rgba(45, 212, 191, 0.34)"
        of tbsNeutral:
          if (i mod 2) == 0: "rgba(148, 163, 184, 0.34)" else: "rgba(148, 163, 184, 0.22)"
    stops.add(fmt"{color} {p0:.3f}%, {color} {p1:.3f}%")
  "linear-gradient(to right, " & stops.join(", ") & ")"

proc formatIterCellText(v: TimelineIterValue): tuple[text: string, isDelta: bool] =
  if v.beforeText.len > 0 and v.afterText.len > 0 and v.beforeText != v.afterText:
    (text: v.beforeText & "→" & v.afterText, isDelta: true)
  elif v.value.len > 0:
    (text: v.value, isDelta: false)
  elif v.afterText.len > 0:
    (text: v.afterText, isDelta: false)
  elif v.beforeText.len > 0:
    (text: v.beforeText, isDelta: false)
  else:
    (text: "—", isDelta: false)

# ---------------------------------------------------------------------------
# Canonical Production Chip Builder (`renderFlowVariableChip`!)
# ---------------------------------------------------------------------------

proc buildProductionValueChip*(
    scope, lineIdx, chipIdx: int;
    name, displayText, beforeText, afterText: string;
    mode: FlowValueMode;
    changed, truncated: bool;
    fullValue, tooltip: string;
    includeName: bool;
    maxWidthCss: string;
    onShowFull: proc(meta: TruncatedValueMeta; x, y: float)): dom.Element =
  ## Build a 100% production Omniscience `.ct-omni-value` chip using
  ## `isonim_flow_inline_view.renderFlowVariableChip` (zero look-alike DOM!).
  let bText =
    case mode
    of fvmBefore: displayText
    of fvmBeforeAndAfter: beforeText
    of fvmAfter: ""
  let aText =
    case mode
    of fvmBefore: ""
    of fvmAfter: (if afterText.len > 0: afterText else: displayText.strip(chars = {'\xe2', '\x86', '\x92'}))
    of fvmBeforeAndAfter: afterText
  let capW = if truncated: maxWidthCss else: ""
  let boxes = planFlowValueChip(
    flowMode = "parallel",
    mode = mode,
    index = chipIdx,
    stepCount = scope * 1000 + lineIdx,
    name = name,
    beforeText = bText,
    afterText = aText,
    beforeMaxWidth = capW,
    afterMaxWidth = capW,
    beforeTooltip = tooltip,
    afterTooltip = tooltip)

  let meta = TruncatedValueMeta(name: name, fullValue: fullValue, tooltip: tooltip)
  let showCb = onShowFull
  let handlers = FlowChipHandlers(
    onViewMore: (if truncated:
      proc(input: FlowInput) =
        input.prevent = true
        input.stop = true
        showCb(meta, float(input.x), float(input.y))
    else: nil))

  let node = renderFlowVariableChip[WebRenderer, isonim_dom.Element](
    WebRenderer(),
    flowMode = "parallel",
    name = name,
    boxes = boxes,
    iteration = 0,
    showName = includeName,
    viewMore = truncated,
    style = @[],
    handlers = handlers)
  result = cast[dom.Element](node)
  fdmAddClass(result, cstring"ct-flow-ed-chip")
  if changed:
    fdmAddClass(result, cstring"ct-flow-chip-changed")
  if tooltip.len > 0:
    result.setAttribute(cstring"title", cstring(tooltip))

proc scenarioSourceText(sc: FlowDisplayScenario): string =
  var lines: seq[string] = @[]
  for ln in sc.lines:
    lines.add(ln.text)
  lines.join("\n")

proc modeLabel(m: OmniscienceDisplayMode): string =
  case m
  of odmDefault: "Default"
  of odmMultiline: "Multiline"
  of odmInline: "Inline"
  of odmLoopTimeline: "Loop Timeline"

proc modeDataKey(m: OmniscienceDisplayMode): string =
  case m
  of odmDefault: "default"
  of odmMultiline: "multiline"
  of odmInline: "inline"
  of odmLoopTimeline: "timeline"

proc backendDataKey(b: EditorBackendKind): string =
  case b
  of ebkMonaco: "monaco"
  of ebkSharedEditor: "shared-editor"

proc filterLabel(f: FlowValueDisplayFilter): string =
  case f
  of fvdfBefore: "Before"
  of fvdfAfter: "After"
  of fvdfBeforeAndAfter: "Before→After"

proc filterDataKey(f: FlowValueDisplayFilter): string =
  case f
  of fvdfBefore: "before"
  of fvdfAfter: "after"
  of fvdfBeforeAndAfter: "both"

# Closure-safe event binders for Nim's JS backend.
proc bindModeChoice(el: dom.Node; mode: OmniscienceDisplayMode;
                    onPick: proc(m: OmniscienceDisplayMode)) =
  fdmBindClick(el, proc() = onPick(mode))

proc bindFilterChoice(el: dom.Node; flt: FlowValueDisplayFilter;
                      onPick: proc(f: FlowValueDisplayFilter)) =
  fdmBindClick(el, proc() = onPick(flt))

proc bindLoopFitClick(el: dom.Node; loopId: int; onFit: proc(id: int)) =
  fdmBindClick(el, proc() = onFit(loopId))

proc bindLoopIterClick(el: dom.Node; loopId, iter: int;
                       onPick: proc(id, it: int)) =
  fdmBindClick(el, proc() = onPick(loopId, iter))

proc buildLoopControlNode(
    position, stepCount, loopId, activeIter, maxIt: int;
    onPick: proc(id, it: int)): dom.Node =
  ## Closure-safe wrapper around `renderFlowLoopControl` so each loop in a
  ## multi-loop file captures its OWN `loopId` and `activeIter` on Nim's JS backend!
  let node = renderFlowLoopControl[WebRenderer, isonim_dom.Element](
    WebRenderer(),
    FlowLoopControl(
      position: position,
      stepCount: stepCount,
      live: true,
      iteration: activeIter,
      allIterations: maxIt,
      canBack: activeIter > 0,
      canForward: activeIter < maxIt),
    @[],
    FlowLoopControlHandlers(
      onBack: proc(inp: FlowInput) =
        inp.prevent = true; inp.stop = true
        onPick(loopId, activeIter - 1),
      onForward: proc(inp: FlowInput) =
        inp.prevent = true; inp.stop = true
        onPick(loopId, activeIter + 1),
      onCommit: proc(it: int; viaBlur: bool) =
        onPick(loopId, it)))
  result = cast[dom.Node](node)
  fdmStopMouseDown(result)

proc attachDeferredLoopSlider(
    sliderNode: dom.Node;
    loopId, maxIt, activeIter: int;
    onPick: proc(id, it: int)) =
  ## Closure-safe `noUiSlider` mount so each loop's slider updates its OWN `loopId`!
  discard ensureFlowLoopSliderWhenLaidOut(sliderNode, maxIt, activeIter,
    proc(it: int) = onPick(loopId, it))

proc bindLoopTrackEvents(
    trackEl: dom.Element;
    specs: seq[TimelineLoopSpec];
    timeline: ZoomableLoopTimelineLayout;
    loopId, lineNum: int;
    varName: string;
    clickFocuses: bool;
    onHover: proc(hit: LoopVarHoverResult; lineNum: int; cx, cy: float);
    onLeave: proc();
    onFit: proc(id: int)) =
  fdmBindHoverAndFocus(
    trackEl,
    onMove = proc(localX, cx, cy: float) =
      let hit = resolveLoopVarHover(specs, timeline, loopId, varName, localX)
      onHover(hit, lineNum, cx, cy),
    onLeave = onLeave,
    onClick = proc() =
      if clickFocuses:
        onFit(loopId))

# ---------------------------------------------------------------------------
# Main Public Mount Proc (Supports BOTH Monaco AND SharedEditor!)
# ---------------------------------------------------------------------------

proc mountOmniscienceInEditor*(
    container: isonim_dom.Element;
    store: ReplayDataStore;
    hooks: FlowMonacoHooks;
    initialMode: OmniscienceDisplayMode;
    backend: EditorBackendKind = ebkMonaco;
    showModeTabs: bool = false;
    timelineFocusedLoopId: int = 1;
    timelineZoomScale: float = 1.0): proc() =
  ## Mount production Omniscience directly inside EITHER Monaco (`ebkMonaco`)
  ## OR `SharedEditor` (`ebkSharedEditor`) using the exact same production
  ## components (`renderFlowVariableChip`, `renderFlowLoopControl`, `noUiSlider`).
  let scope = hooks.nextScope()
  let dispScenario = settlementDisplayScenario()
  let tlScenario = batchVerifierTimelineScenario(
    focusedLoopId = timelineFocusedLoopId,
    zoomScale = timelineZoomScale)

  var currentMode = initialMode
  var currentFilter = fvdfBeforeAndAfter
  var focusedLoopId = timelineFocusedLoopId
  var zoomScale = clamp(timelineZoomScale, TimelineMinZoom, TimelineMaxZoom)
  var editingZoomLoopId = -1
  var scrubbingZoomLoopId = -1
  var snappedToFitFeedback = false
  var tableScrollLeft = 0.0
  var activeIterByLoop = initTable[int, int]()
  if timelineFocusedLoopId == 2:
    activeIterByLoop[1] = 0
    activeIterByLoop[2] = 2
    activeIterByLoop[3] = 12
  else:
    activeIterByLoop[1] = 1
    activeIterByLoop[2] = 18
    activeIterByLoop[3] = 12
  var defaultLoopIter = 2  # Active pass for `for i in 0..4` in Default mode (0..3)
  var disposed = false

  # Demand-driven Core <-> ViewModel viewport & pixel-budget protocol instance!
  var viewportProto = initOmniscienceViewportProtocol()
  var backfillTimerId = 0

  let surface = fdmCreateEl("div", "ct-flow-editor-surface")
  surface.setAttribute(cstring"data-omniscience-mode", cstring(modeDataKey(currentMode)))
  surface.setAttribute(cstring"data-flow-display-mode", cstring(modeDataKey(currentMode)))
  surface.setAttribute(cstring"data-editor-backend", cstring(backendDataKey(backend)))
  surface.setAttribute(cstring"data-flow-filter", cstring(filterDataKey(currentFilter)))
  discard isonim_dom.appendChild(isonim_dom.Node(container), cast[isonim_dom.Node](surface))

  var modeButtons: seq[tuple[mode: OmniscienceDisplayMode, el: dom.Element]] = @[]
  var filterButtons: seq[tuple[flt: FlowValueDisplayFilter, el: dom.Element]] = @[]
  var filterGroupEl: dom.Element = nil
  var repaintFn: proc() = nil

  proc updateSwitcherActiveState() =
    surface.setAttribute(cstring"data-omniscience-mode", cstring(modeDataKey(currentMode)))
    surface.setAttribute(cstring"data-flow-display-mode", cstring(modeDataKey(currentMode)))
    surface.setAttribute(cstring"data-flow-filter", cstring(filterDataKey(currentFilter)))
    for entry in modeButtons:
      if entry.mode == currentMode:
        fdmAddClass(entry.el, cstring"active")
        entry.el.setAttribute(cstring"aria-pressed", cstring"true")
      else:
        fdmRemoveClass(entry.el, cstring"active")
        entry.el.setAttribute(cstring"aria-pressed", cstring"false")
    for entry in filterButtons:
      if entry.flt == currentFilter:
        fdmAddClass(entry.el, cstring"active")
        entry.el.setAttribute(cstring"aria-pressed", cstring"true")
      else:
        fdmRemoveClass(entry.el, cstring"active")
        entry.el.setAttribute(cstring"aria-pressed", cstring"false")
    if not filterGroupEl.isNil:
      fdmSetStyle(filterGroupEl, "display",
                  if currentMode == odmLoopTimeline: "none" else: "inline-flex")

  if showModeTabs:
    let bar = fdmCreateEl("div", "ct-flow-editor-switcher")
    let modeGrp = fdmCreateEl("div", "ct-flow-switcher-group")
    modeGrp.setAttribute(cstring"role", cstring"tablist")
    proc onPickMode(targetMode: OmniscienceDisplayMode) =
      if currentMode != targetMode:
        currentMode = targetMode
        updateSwitcherActiveState()
        if repaintFn != nil: repaintFn()
    for m in [odmDefault, odmMultiline, odmInline, odmLoopTimeline]:
      let btn = fdmCreateEl("button", "ct-flow-switcher-btn")
      btn.setAttribute(cstring"type", cstring"button")
      btn.setAttribute(cstring"data-flow-mode-btn", cstring(modeDataKey(m)))
      fdmText(btn, modeLabel(m))
      bindModeChoice(btn, m, onPickMode)
      modeGrp.appendChild(btn)
      modeButtons.add((m, btn))
    bar.appendChild(modeGrp)

    filterGroupEl = fdmCreateEl("div", "ct-flow-switcher-group ct-flow-filter-group")
    proc onPickFilter(targetFilter: FlowValueDisplayFilter) =
      if currentFilter != targetFilter:
        currentFilter = targetFilter
        updateSwitcherActiveState()
        if repaintFn != nil: repaintFn()
    for f in [fvdfBefore, fvdfAfter, fvdfBeforeAndAfter]:
      let btn = fdmCreateEl("button", "ct-flow-switcher-btn")
      btn.setAttribute(cstring"type", cstring"button")
      btn.setAttribute(cstring"data-flow-filter-btn", cstring(filterDataKey(f)))
      fdmText(btn, filterLabel(f))
      bindFilterChoice(btn, f, onPickFilter)
      filterGroupEl.appendChild(btn)
      filterButtons.add((f, btn))
    bar.appendChild(filterGroupEl)
    surface.appendChild(bar)
    updateSwitcherActiveState()

  let editorWrap = fdmCreateEl("div", "ct-flow-monaco-wrap")
  surface.appendChild(editorWrap)
  let editorVm = createEditorVM(store)
  let initPath =
    if currentMode == odmLoopTimeline: tlScenario.path else: dispScenario.path
  let initStopLine =
    if currentMode == odmLoopTimeline: tlScenario.stopLine else: dispScenario.stopLine
  editorVm.setCursor(initStopLine, 5)
  let host = mountIsoNimEditor(cast[isonim_dom.Element](editorWrap),
                               editorVm, scope, initPath, false, 0)
  isonim_dom.setAttribute(host, cstring"data-story-pending", cstring(backendDataKey(backend)))

  let popoverEl = fdmCreateEl("div", "ct-flow-full-value-popover")
  popoverEl.setAttribute(cstring"hidden", cstring"hidden")
  surface.appendChild(popoverEl)

  let hoverTooltipEl = fdmCreateEl("div", "ct-flow-loop-hover-tooltip")
  hoverTooltipEl.setAttribute(cstring"hidden", cstring"hidden")
  surface.appendChild(hoverTooltipEl)

  var editor: MonacoEditor = nil
  var sharedEd: SharedEditor = nil
  var model: js = nil
  var baseDecoCollection: js = nil
  var inlineDecoCollection: js = nil
  var contentWidgets: seq[js] = @[]
  var viewZoneIds: seq[int] = @[]
  var activeSliderNodes: seq[dom.Node] = @[]
  var layoutDisposable: JsObject = nil
  var themeDisposable: JsObject = nil
  var resizeTimerId = 0
  var lastPaintedSource = ""
  var lastPaintedWidth = 0
  var truncatedInlayMap = initTable[string, TruncatedValueMeta]()
  var hoverCursors: seq[tuple[loopId: int, el: dom.Element]] = @[]

  proc hidePopover() =
    popoverEl.setAttribute(cstring"hidden", cstring"hidden")

  proc showPopover(meta: TruncatedValueMeta; clientX, clientY: float) =
    fdmClearElement(popoverEl)
    let hdr = fdmCreateEl("div", "ct-flow-popover-header")
    let title = fdmCreateEl("span", "ct-flow-popover-title")
    fdmText(title, meta.name)
    hdr.appendChild(title)

    let actions = fdmCreateEl("div", "ct-flow-popover-actions")
    let copyBtn = fdmCreateEl("button", "ct-flow-popover-btn")
    copyBtn.setAttribute(cstring"type", cstring"button")
    fdmText(copyBtn, "Copy")
    let fullCopy = meta.fullValue
    fdmBindClick(copyBtn, proc() =
      fdmCopyToClipboard(cstring(fullCopy))
      fdmClearElement(copyBtn)
      fdmText(copyBtn, "Copied"))
    actions.appendChild(copyBtn)

    let closeBtn = fdmCreateEl("button", "ct-flow-popover-btn")
    closeBtn.setAttribute(cstring"type", cstring"button")
    closeBtn.setAttribute(cstring"aria-label", cstring"Close popover")
    fdmText(closeBtn, "×")
    fdmBindClick(closeBtn, proc() = hidePopover())
    actions.appendChild(closeBtn)
    hdr.appendChild(actions)
    popoverEl.appendChild(hdr)

    if meta.tooltip.len > 0:
      let sub = fdmCreateEl("div", "ct-flow-popover-sub")
      fdmText(sub, meta.tooltip)
      popoverEl.appendChild(sub)

    let valEl = fdmCreateEl("code", "ct-flow-popover-value")
    fdmText(valEl, meta.fullValue)
    popoverEl.appendChild(valEl)

    popoverEl.removeAttribute(cstring"hidden")
    fdmPositionFloating(popoverEl, surface, clientX, clientY)

  proc hideHoverTooltip() =
    hoverTooltipEl.setAttribute(cstring"hidden", cstring"hidden")
    for cur in hoverCursors:
      fdmSetStyle(cur.el, "display", "none")

  proc showHoverTooltip(varHit: LoopVarHoverResult; lineNum: int;
                        clientX, clientY: float) =
    if not varHit.base.hit:
      hideHoverTooltip()
      return
    let h = varHit.base
    # Demand-driven P0 Urgent On-Demand Hover Fetch via `OmniscienceViewportProtocol`!
    var protocolTag = "cache"
    if varHit.variableName.len > 0:
      let lookup = viewportProto.lookupOrRequestHoverTooltip(
        h.loopId, lineNum, varHit.variableName, h.iteration)
      if not lookup.hitCache:
        # P0 preempts all queued P1/P2 backfill and fulfills immediately on-demand.
        let urgentBatch = viewportProto.nextFetchBatch(maxRequests = 4)
        viewportProto.fulfillFromSpecs(tlScenario.loops, urgentBatch)
        protocolTag = "on-demand-P0"
      surface.setAttribute(cstring"data-protocol-cache-hits",
                           cstring($viewportProto.stats.cacheHits))
      surface.setAttribute(cstring"data-protocol-urgent-fetches",
                           cstring($viewportProto.stats.urgentHoverRequests))

    for cur in hoverCursors:
      if cur.loopId == h.loopId:
        fdmSetStyle(cur.el, "display", "block")
        fdmSetStyle(cur.el, "left", fmt"{h.anchorXPx:.1f}px")
      else:
        fdmSetStyle(cur.el, "display", "none")

    fdmClearElement(hoverTooltipEl)
    let hdr = fdmCreateEl("div", "ct-flow-tooltip-hdr")
    let iterLabel =
      if h.loopId == 2 and h.parentIteration >= 0:
        fmt"b = {h.parentIteration} · i = {h.iteration mod 16} (iteration {h.iteration} from 63)"
      elif h.loopId == 1:
        fmt"b = {h.iteration} (iteration {h.iteration} from 3)"
      else:
        fmt"step = {h.iteration} (iteration {h.iteration} from 47)"
    fdmText(hdr, iterLabel)
    hoverTooltipEl.appendChild(hdr)

    if varHit.variableName.len > 0 and varHit.variableValue.len > 0:
      let primary = fdmCreateEl("div", "ct-flow-tooltip-primary")
      let kEl = fdmCreateEl("span", "ct-flow-tooltip-var")
      fdmText(kEl, varHit.variableName & " = ")
      let vEl = fdmCreateEl("span", "ct-flow-tooltip-val")
      fdmText(vEl, varHit.variableValue)
      primary.appendChild(kEl)
      primary.appendChild(vEl)
      hoverTooltipEl.appendChild(primary)

    if h.values.len > 0:
      let list = fdmCreateEl("div", "ct-flow-tooltip-rows")
      for v in h.values:
        if v.name == varHit.variableName:
          continue
        let (txt, _) = formatIterCellText(v)
        let rowEl = fdmCreateEl("div", "ct-flow-tooltip-row")
        let nSpan = fdmCreateEl("span", "ct-flow-tooltip-k")
        fdmText(nSpan, v.name)
        let vSpan = fdmCreateEl("span", "ct-flow-tooltip-v")
        fdmText(vSpan, txt)
        rowEl.appendChild(nSpan)
        rowEl.appendChild(vSpan)
        list.appendChild(rowEl)
      hoverTooltipEl.appendChild(list)

    if h.tier != ttValues:
      let hint = fdmCreateEl("div", "ct-flow-tooltip-hint")
      fdmText(hint, "Click strip or press Fit to expand this loop")
      hoverTooltipEl.appendChild(hint)

    hoverTooltipEl.setAttribute(cstring"data-hover-loop", cstring($h.loopId))
    hoverTooltipEl.setAttribute(cstring"data-hover-iter", cstring($h.iteration))
    hoverTooltipEl.setAttribute(cstring"data-hover-var", cstring(varHit.variableName))
    hoverTooltipEl.setAttribute(cstring"data-protocol-source", cstring(protocolTag))
    hoverTooltipEl.removeAttribute(cstring"hidden")
    fdmPositionFloating(hoverTooltipEl, surface, clientX, clientY)

  proc scheduleBackgroundBackfill() =
    if backfillTimerId != 0:
      fdmClearTimeout(backfillTimerId)
      backfillTimerId = 0
    if disposed or viewportProto.pendingQueue.len == 0:
      return
    backfillTimerId = fdmSetTimeout(proc() =
      backfillTimerId = 0
      if disposed: return
      let batch = viewportProto.nextFetchBatch(maxRequests = 12)
      if batch.len > 0:
        viewportProto.fulfillFromSpecs(tlScenario.loops, batch)
        surface.setAttribute(cstring"data-protocol-cached-cells",
                             cstring($viewportProto.cellCache.len))
      if viewportProto.pendingQueue.len > 0:
        scheduleBackgroundBackfill(), 40)

  proc clearOverlays() =
    if backfillTimerId != 0:
      fdmClearTimeout(backfillTimerId)
      backfillTimerId = 0
    for sNode in activeSliderNodes:
      destroyFlowLoopSlider(sNode)
    activeSliderNodes = @[]
    if editor.isNil: return
    for w in contentWidgets:
      editor.udRemoveContentWidget(w)
    contentWidgets = @[]
    if viewZoneIds.len > 0:
      fdmRemoveAllViewZones(editor, viewZoneIds)
      viewZoneIds = @[]
    if not inlineDecoCollection.isNil:
      inlineDecoCollection.udCollectionSet((newSeq[JsObject]()).toJs)
    truncatedInlayMap.clear()
    hoverCursors = @[]
    hidePopover()
    hideHoverTooltip()

  proc applyBaseDecorations(stopLn: int; isLoopScenario: bool) =
    var decs: seq[JsObject] = @[]
    let execCls = cstring(executionLineClass(stopLn))
    decs.add(js{
      range: js{ startLineNumber: stopLn, startColumn: 1,
                 endLineNumber: stopLn, endColumn: 1 },
      options: js{ isWholeLine: true, className: execCls }
    })
    if not isLoopScenario:
      let line9 = dispScenario.lines[8].text
      let rejPos = line9.find("rejected += 1;")
      if rejPos >= 0:
        let sCol = rejPos + 1
        let eCol = sCol + "rejected += 1;".len
        decs.add(js{
          range: js{ startLineNumber: 9, startColumn: sCol,
                     endLineNumber: 9, endColumn: eCol },
          options: js{ isWholeLine: false, inlineClassName: cstring"line-flow-skip" }
        })
      let line7 = dispScenario.lines[6].text
      let condPos = line7.find("debit <= 300")
      if condPos >= 0:
        let sCol = condPos + 1
        let eCol = sCol + "debit <= 300".len
        decs.add(js{
          range: js{ startLineNumber: 7, startColumn: sCol,
                     endLineNumber: 7, endColumn: eCol },
          options: js{ isWholeLine: false, className: cstring"flow-cond-true" }
        })
    else:
      let line9 = tlScenario.sourceLines[8]
      let condPos = line9.find("deb <= 52")
      if condPos >= 0:
        let sCol = condPos + 1
        let eCol = sCol + "deb <= 52".len
        decs.add(js{
          range: js{ startLineNumber: 9, startColumn: sCol,
                     endLineNumber: 9, endColumn: eCol },
          options: js{ isWholeLine: false, className: cstring"flow-cond-true" }
        })

    if baseDecoCollection.isNil:
      baseDecoCollection = editor.udCreateDecorationsCollection(decs.toJs)
    else:
      baseDecoCollection.udCollectionSet(decs.toJs)

  proc addZonesBatched(zones: seq[FlowZoneSpec]) =
    var afterLines: seq[int] = @[]
    var heights: seq[int] = @[]
    var nodes: seq[dom.Node] = @[]
    for z in zones:
      afterLines.add(z.afterLine)
      heights.add(z.heightPx)
      nodes.add(z.domNode)
    viewZoneIds = fdmBatchReplaceViewZones(editor, viewZoneIds, afterLines, heights, nodes)

  # -------------------------------------------------------------------------
  # Mode 1: Default Shipped Omniscience (replaces orphaned `Panels/Flow`)
  #   - Production `.ct-omni-value` chips beside each executed line
  #   - Shipped `renderFlowLoopControl` + `noUiSlider` above `for i in 0..4`
  # -------------------------------------------------------------------------
  proc renderDefaultMode() =
    var sourceLines: seq[string] = @[]
    for ln in dispScenario.lines: sourceLines.add(ln.text)

    # Interactive pass values for the 4 passes of `for i in 0..4`.
    let passAmts = [180, 290, 250, 210]
    let passPrevSums = [0, 180, 470, 730]
    let passNextSums = [180, 470, 730, 950]
    let p = clamp(defaultLoopIter, 0, 3)
    let pAmt = passAmts[p]
    let pDebit = pAmt + 10

    var annotatedLines: seq[int] = @[]
    for ln in dispScenario.lines:
      if ln.values.len > 0: annotatedLines.add(ln.line)
    let maxCodePx = float(editor.udMaxLineOffset(annotatedLines))
    let railLeftPx = int(ceil(maxCodePx)) + 16
    let contentW = max(520.0, float(editor.udContentWidth()))
    let scrollbarW = float(max(12, fdmGetVerticalScrollbarWidth(editor)))
    let sliderViewportW = max(180.0, contentW - float(railLeftPx) - scrollbarW - 12.0)

    # Shipped loop slider header ViewZone directly above line 4 (`for i in 0..4 {`).
    let zoneEl = fdmCreateEl("div", "flow-view-zone ct-flow-loop-hdr-zone")
    appendIndentGuidesToZone(editor, zoneEl, 3, sourceLines, tabSize = 2)

    let ctrlWrap = fdmCreateEl("div", "ct-flow-loop-hdr-controls")
    let indentPx = fdmGetOffsetForColumn(editor, 4, 3)
    fdmSetStyle(ctrlWrap, "left", fmt"{indentPx:.1f}px")

    let loopCtrl = renderFlowLoopControl[WebRenderer, isonim_dom.Element](
      WebRenderer(),
      FlowLoopControl(
        position: 4,
        stepCount: 40,
        live: true,
        iteration: p,
        allIterations: 3,
        canBack: p > 0,
        canForward: p < 3),
      @[],
      FlowLoopControlHandlers(
        onBack: proc(inp: FlowInput) =
          inp.prevent = true; inp.stop = true
          if defaultLoopIter > 0:
            dec defaultLoopIter
            if repaintFn != nil: repaintFn(),
        onForward: proc(inp: FlowInput) =
          inp.prevent = true; inp.stop = true
          if defaultLoopIter < 3:
            inc defaultLoopIter
            if repaintFn != nil: repaintFn(),
        onCommit: proc(it: int; viaBlur: bool) =
          let c = clamp(it, 0, 3)
          if c != defaultLoopIter:
            defaultLoopIter = c
            if repaintFn != nil: repaintFn()))
    fdmStopMouseDown(cast[dom.Node](loopCtrl))
    ctrlWrap.appendChild(cast[dom.Node](loopCtrl))
    zoneEl.appendChild(ctrlWrap)

    let sliderHost = fdmCreateEl("div", "ct-flow-loop-hdr-slider-host")
    fdmSetStyle(sliderHost, "left", $railLeftPx & "px")
    fdmSetStyle(sliderHost, "width", fmt"{min(sliderViewportW, 320.0):.1f}px")
    let sliderContainer = flowLoopSliderContainerDom(
      cstring(fmt"ct-omni-def-slider-{scope}"), "review-loop-slider")
    let sliderTrackNode = sliderContainer.firstChild
    sliderHost.appendChild(sliderContainer)
    fdmStopMouseDown(sliderHost)
    zoneEl.appendChild(sliderHost)

    addZonesBatched(@[FlowZoneSpec(afterLine: 3, isLoopHeader: true, heightPx: 30, domNode: zoneEl)])
    activeSliderNodes.add(sliderTrackNode)
    discard ensureFlowLoopSliderWhenLaidOut(sliderTrackNode, 3, p, proc(it: int) =
      let c = clamp(it, 0, 3)
      if c != defaultLoopIter:
        defaultLoopIter = c
        if repaintFn != nil: repaintFn())

    # Production `.ct-omni-value` chips beside every evaluated line.
    for ln in dispScenario.lines:
      if ln.values.len == 0: continue
      var lineVals = ln.values
      # Reflect the interactive loop iteration `p` live on lines 4..8!
      case ln.line
      of 4:
        lineVals = @[FlowExprValueInput(
          name: "i", beforeText: $(max(0, p - 1)), afterText: $p,
          hasBefore: p > 0, hasAfter: true)]
      of 5:
        lineVals = @[
          FlowExprValueInput(name: "amt", afterText: $pAmt, hasAfter: true),
          FlowExprValueInput(name: "i", beforeText: $p, hasBefore: true)]
      of 6:
        lineVals = @[
          FlowExprValueInput(name: "debit", afterText: $pDebit, hasAfter: true),
          FlowExprValueInput(name: "amt", beforeText: $pAmt, hasBefore: true),
          FlowExprValueInput(name: "fee", beforeText: "10", hasBefore: true)]
      of 7:
        lineVals = @[FlowExprValueInput(name: "debit", beforeText: $pDebit, hasBefore: true)]
      of 8:
        lineVals = @[
          FlowExprValueInput(name: "sum", beforeText: $passPrevSums[p],
                             afterText: $passNextSums[p],
                             hasBefore: true, hasAfter: true),
          FlowExprValueInput(name: "debit", beforeText: $pDebit, hasBefore: true)]
      else: discard

      let hostDiv = fdmCreateEl("div", "ct-omni-default-widget-host")
      let rowDiv = fdmCreateEl("div", "ct-omni-default-row")
      fdmSetStyle(rowDiv, "marginLeft", $railLeftPx & "px")
      rowDiv.setAttribute(cstring"data-flow-line", cstring($ln.line))

      for idx, v in lineVals:
        let mode =
          case currentFilter
          of fvdfBefore:
            if v.hasBefore: fvmBefore else: fvmAfter
          of fvdfAfter:
            if v.hasAfter: fvmAfter else: fvmBefore
          of fvdfBeforeAndAfter:
            if v.hasBefore and v.hasAfter and v.beforeText != v.afterText: fvmBeforeAndAfter
            elif v.hasAfter: fvmAfter
            else: fvmBefore
        let rawVal =
          case mode
          of fvmBefore: v.beforeText
          of fvmAfter: v.afterText
          of fvmBeforeAndAfter: v.beforeText & " => " & v.afterText
        let trunc = rawVal.len > DefaultFlowInlineMaxChars
        let chip = buildProductionValueChip(
          scope = scope, lineIdx = ln.line, chipIdx = idx,
          name = v.name,
          displayText = rawVal,
          beforeText = v.beforeText,
          afterText = v.afterText,
          mode = mode,
          changed = (mode == fvmBeforeAndAfter),
          truncated = trunc,
          fullValue = rawVal,
          tooltip = v.tooltip,
          includeName = true,
          maxWidthCss = "30ch",
          onShowFull = showPopover)
        rowDiv.appendChild(chip)

      hostDiv.appendChild(rowDiv)
      let wid = udContentWidget(cstring(fmt"ct-omni-def-{scope}-{ln.line}"),
                                hostDiv, ln.line)
      editor.udAddContentWidget(wid)
      contentWidgets.add(wid)

  # -------------------------------------------------------------------------
  # Mode 2: Multiline (1 Variable Per Separate Sub-Line, Rightmost-on-Top ->
  #         Leftmost-on-Bottom, SVG T-cap from Middle of First Letter,
  #         Unbroken ViewZone Indent Guides, 80ch Max Width, Shipped Chips!)
  # -------------------------------------------------------------------------
  proc renderMultilineMode() =
    let cw = editor.reviewCharWidthPx(DefaultEditorFontSize)
    var sourceLines: seq[string] = @[]
    for ln in dispScenario.lines: sourceLines.add(ln.text)

    var zones: seq[FlowZoneSpec] = @[]
    const ZoneTopPad = 9
    const BoxH = 24
    const RowGap = 5
    const SubLineStride = BoxH + RowGap
    const ZoneBottomPad = 9

    for ln in dispScenario.lines:
      if ln.values.len == 0:
        continue
      # Generous 80ch max width in Multiline so 64-hex `hash` renders untruncated!
      let anns = computeMultilineAnnotations(
        ln.text, ln.values, charWidthPx = cw, filter = currentFilter,
        maxValueChars = FlowMultilineMaxValueChars, includeName = true)
      if anns.len == 0:
        continue

      let zoneH = ZoneTopPad + anns.len * SubLineStride - RowGap + ZoneBottomPad
      let zoneEl = fdmCreateEl("div", "flow-view-zone ct-flow-ml-zone")
      zoneEl.setAttribute(cstring"data-flow-line", cstring($ln.line))
      zoneEl.setAttribute(cstring"data-flow-var-count", cstring($anns.len))

      # Continuous unbroken indentation guides through the inserted ViewZone!
      appendIndentGuidesToZone(editor, zoneEl, ln.line, sourceLines, tabSize = 2)

      for idx, ann in anns:
        let topPx = ZoneTopPad + ann.rowIndex * SubLineStride
        let subEl = fdmCreateEl("div", "ct-flow-ml-subline")
        subEl.setAttribute(cstring"data-flow-line", cstring($ln.line))
        subEl.setAttribute(cstring"data-flow-var", cstring(ann.name))
        subEl.setAttribute(cstring"data-flow-row-index", cstring($ann.rowIndex))
        subEl.setAttribute(cstring"data-flow-target-col", cstring($ann.targetCol))
        fdmSetStyle(subEl, "top", $topPx & "px")
        fdmSetStyle(subEl, "height", $BoxH & "px")

        let xPx =
          if ann.foundInSource:
            fdmGetOffsetForColumn(editor, ln.line, ann.targetCol + 1)
          else:
            fdmGetOffsetForColumn(editor, ln.line, ln.text.len + 1) + 16.0

        # Vertical connector starts RIGHT FROM THE MIDDLE OF THE FIRST LETTER
        # (`xPx + cw * 0.5`) with subtle T-cap and dimmer wider-spaced dashes!
        if ann.needsConnector:
          let firstLetterMidX = xPx + cw * 0.5
          zoneEl.appendChild(buildVerticalTConnectorSvg(
            firstLetterMidX, 2.0, float(topPx), ann.name, ann.rowIndex))

        let cellWrap = fdmCreateEl("div", "ct-flow-ml-cell-wrap")
        fdmSetStyle(cellWrap, "left", fmt"{xPx:.1f}px")
        cellWrap.setAttribute(cstring"data-flow-var", cstring(ann.name))
        cellWrap.setAttribute(cstring"data-flow-row-index", cstring($ann.rowIndex))

        let chip = buildProductionValueChip(
          scope = scope, lineIdx = ln.line, chipIdx = idx,
          name = ann.name,
          displayText = ann.value,
          beforeText = ann.beforeText,
          afterText = ann.afterText,
          mode = ann.mode,
          changed = ann.changed,
          truncated = ann.truncated,
          fullValue = ann.fullValue,
          tooltip = (if ann.truncated: ann.name & " = " & ann.fullValue else: ""),
          includeName = true,
          maxWidthCss = "80ch",
          onShowFull = showPopover)
        fdmAddClass(chip, cstring"ct-flow-ml-cell")
        cellWrap.appendChild(chip)
        subEl.appendChild(cellWrap)
        zoneEl.appendChild(subEl)

      zones.add(FlowZoneSpec(
        afterLine: ln.line,
        heightPx: zoneH,
        domNode: zoneEl))

    addZonesBatched(zones)

  # -------------------------------------------------------------------------
  # Mode 3: Inline Token-Level `after` `injectedText` Inlays
  #         (Styled identically to shipped `.ct-omni-value`!)
  # -------------------------------------------------------------------------
  proc renderInlineMode() =
    var decs: seq[JsObject] = @[]
    for ln in dispScenario.lines:
      if ln.values.len == 0:
        continue
      let inlays = computeInlineInlayPlacements(
        ln.text, ln.values, filter = currentFilter,
        maxValueChars = DefaultFlowInlineMaxChars)
      for idx, inlay in inlays:
        let lineNum = ln.line
        let col = inlay.anchorColumn
        let popKey = fmt"ct-flow-inlay-pop-{lineNum}-{idx}"
        let truncCls = if inlay.truncated: " ct-flow-inline-truncated " & popKey else: ""
        if inlay.truncated:
          truncatedInlayMap[popKey] = TruncatedValueMeta(
            name: inlay.name,
            fullValue: inlay.fullText,
            tooltip: "Click to inspect full 254-bit Field value")

        let nextCh = if col >= 1 and col <= ln.text.len: ln.text[col - 1] else: ' '
        let tightRightCls =
          if nextCh in {',', ';'}: " ct-flow-inline-tight-r"
          elif nextCh in {')', ']', '}'}: " ct-flow-inline-paren-r"
          else: ""
        let hoverVal = cstring(inlay.name & " = `" & inlay.fullText & "`")

        proc pushInlayPart(txt, cls: string) =
          decs.add(js{
            range: js{
              startLineNumber: lineNum,
              startColumn: col,
              endLineNumber: lineNum,
              endColumn: col
            },
            options: js{
              showIfCollapsed: true,
              after: js{
                content: cstring(txt),
                inlineClassName: cstring(cls),
                inlineClassNameAffectsLetterSpacing: true,
                cursorStops: 0
              },
              hoverMessage: js{ value: hoverVal }
            }
          })

        case inlay.mode
        of fvmBeforeAndAfter:
          pushInlayPart(inlay.beforeText,
            "ct-flow-inline-inlay ct-flow-inline-changed ct-flow-inline-seg-l ct-flow-inline-seg-before" & truncCls)
          pushInlayPart("=>",
            "ct-flow-inline-inlay ct-flow-inline-changed ct-flow-inline-seg-m ct-flow-inline-seg-arrow" & truncCls)
          pushInlayPart(inlay.afterText,
            "ct-flow-inline-inlay ct-flow-inline-changed ct-flow-inline-seg-r ct-flow-inline-seg-after" & truncCls & tightRightCls)
        of fvmAfter:
          pushInlayPart("=>",
            "ct-flow-inline-inlay ct-flow-inline-write ct-flow-inline-seg-l ct-flow-inline-seg-arrow" & truncCls)
          pushInlayPart(inlay.afterText,
            "ct-flow-inline-inlay ct-flow-inline-write ct-flow-inline-seg-r ct-flow-inline-seg-after" & truncCls & tightRightCls)
        of fvmBefore:
          pushInlayPart("=" & inlay.displayText,
            "ct-flow-inline-inlay" & truncCls & tightRightCls)

    if inlineDecoCollection.isNil:
      inlineDecoCollection = editor.udCreateDecorationsCollection(decs.toJs)
    else:
      inlineDecoCollection.udCollectionSet(decs.toJs)

  # -------------------------------------------------------------------------
  # Mode 4: In-Editor Zoomable Loop-Iteration Timeline
  #   - Shipped `renderFlowLoopControl` (`< iteration [N] from M >`)
  #   - Always-visible `Fit` button (= focus operation: fits loop columns to ideal width!)
  #   - Hover-only zoom percentage control (`< 100% >`, editable & exponential drag)
  #   - Shipped `noUiSlider` spanning the column area (NO fake "Batch 0" headers!)
  #   - Loop variable values (`b`, `i`, `step`) directly ON the `for` line below slider!
  #   - NO bottom horizontal scrollbar: moving to any iteration scrolls its column in view!
  #   - Live `OmniscienceViewportProtocol` pixel-budget negotiation + P0/P1/P2 queue!
  # -------------------------------------------------------------------------
  proc renderLoopTimelineMode() =
    let cw = editor.reviewCharWidthPx(DefaultEditorFontSize)
    let isLight = fdmIsLightTheme()
    let contentW = max(560.0, float(editor.udContentWidth()))

    var loopBodyLines: seq[int] = @[]
    for lp in tlScenario.loops:
      for ln in lp.firstLine .. lp.lastLine:
        if ln notin loopBodyLines:
          loopBodyLines.add(ln)
    if loopBodyLines.len == 0:
      for i in 1 .. tlScenario.sourceLines.len: loopBodyLines.add(i)
    let maxCodePx = float(editor.udMaxLineOffset(loopBodyLines))

    # Reserve clean room past code AND past shipped loop control + Fit + hover zoom %
    # so `< iteration [N] from M > [Fit] [< 100% >]` NEVER touches the right-side slider!
    let minHeaderLeftPx = 376.0
    let tableStartPx = int(ceil(max(maxCodePx + 14.0, minHeaderLeftPx)))
    let scrollbarW = float(max(12, fdmGetVerticalScrollbarWidth(editor)))
    let tableViewportPx = max(220.0, contentW - float(tableStartPx) - scrollbarW - 10.0)

    let plan = computeMultilineLoopTableLayout(
      tlScenario.sourceLines,
      tlScenario.loops,
      focusedLoopId = focusedLoopId,
      zoomScale = zoomScale,
      editorContentWidthPx = float(tableStartPx) + tableViewportPx + 16.0,
      charWidthPx = cw,
      railGapPx = 12.0,
      minLegiblePx = 76.0,
      minShrinkPx = 14.0)

    let timeline = computeZoomableLoopTimeline(
      tlScenario.loops,
      focusedLoopId = focusedLoopId,
      zoomScale = zoomScale,
      viewportWidthPx = tableViewportPx,
      minLegiblePx = 76.0,
      minShrinkPx = 14.0)

    let focusedFitZoom = computeFitZoomScale(
      tlScenario.loops,
      focusedLoopId = focusedLoopId,
      viewportWidthPx = tableViewportPx,
      minLegiblePx = 76.0,
      minShrinkPx = 14.0)

    let maxScroll = max(0.0, timeline.totalWidthPx - tableViewportPx)
    tableScrollLeft = clamp(tableScrollLeft, 0.0, maxScroll)

    # Demand-driven Core <-> ViewModel viewport & pixel-budget negotiation!
    var syncedPlan = plan
    syncedPlan.timeline = timeline
    viewportProto.syncViewport(
      syncedPlan,
      firstVisibleLine = 1,
      lastVisibleLine = tlScenario.sourceLines.len,
      scrollLeftPx = tableScrollLeft,
      viewportWidthPx = tableViewportPx,
      activeIterations = activeIterByLoop,
      backfillRadius = 8)
    # Fulfill P1 (Immediate Visible Screen: exact visible cells + W pixel buckets) synchronously.
    var p1Guard = 0
    while p1Guard < 64 and viewportProto.pendingQueue.len > 0:
      inc p1Guard
      let nextB = viewportProto.nextFetchBatch(maxRequests = 16)
      var hasVisible = false
      var deferredP2: seq[OmniscienceFetchRequest] = @[]
      var immediateP01: seq[OmniscienceFetchRequest] = @[]
      for req in nextB:
        if req.priority <= ofpVisibleScreen:
          immediateP01.add(req)
          hasVisible = true
        else:
          deferredP2.add(req)
      if immediateP01.len > 0:
        viewportProto.fulfillFromSpecs(tlScenario.loops, immediateP01)
      if deferredP2.len > 0:
        for d in deferredP2: viewportProto.pendingQueue.add(d)
        if not hasVisible:
          break
    scheduleBackgroundBackfill()

    let isAtFit = abs(zoomScale - focusedFitZoom) <= max(0.015 * focusedFitZoom, 0.008)
    surface.setAttribute(cstring"data-focused-loop", cstring($timeline.focusedLoopId))
    surface.setAttribute(cstring"data-zoom-scale", cstring(fmt"{timeline.zoomScale:.3f}"))
    surface.setAttribute(cstring"data-fit-zoom", cstring(fmt"{focusedFitZoom:.3f}"))
    surface.setAttribute(cstring"data-at-fit", cstring(if isAtFit: "true" else: "false"))
    surface.setAttribute(cstring"data-table-start-px", cstring($tableStartPx))
    surface.setAttribute(cstring"data-protocol-epoch", cstring($viewportProto.viewportEpoch))
    surface.setAttribute(cstring"data-protocol-cached-cells", cstring($viewportProto.cellCache.len))

    proc findTrack(loopId: int): TimelineLoopTrack =
      for tr in timeline.tracks:
        if tr.loopId == loopId:
          return tr
      timeline.tracks[0]

    proc findBudget(loopId: int): OmniscienceLoopViewportBudget =
      for b in viewportProto.lastPlan.budgets:
        if b.loopId == loopId:
          return b
      OmniscienceLoopViewportBudget(loopId: loopId, pixelBucketCount: 64)

    proc activeIterFor(loopId, count: int): int =
      if count <= 0: return 0
      let raw = if activeIterByLoop.hasKey(loopId): activeIterByLoop[loopId] else: 0
      clamp(raw, 0, count - 1)

    proc setActiveIter(loopId, iter: int) =
      var targetCount = 1
      var targetParent = -1
      for lp in tlScenario.loops:
        if lp.loopId == loopId:
          targetCount = max(1, lp.iterationCount)
          targetParent = lp.parentLoopId
          break
      let clamped = clamp(iter, 0, targetCount - 1)
      activeIterByLoop[loopId] = clamped
      # Sync parent/child loop iterations cleanly.
      if targetParent >= 0:
        for lp in tlScenario.loops:
          if lp.loopId == targetParent and lp.iterationCount > 0:
            let perParent = max(1, targetCount div lp.iterationCount)
            activeIterByLoop[targetParent] = clamp(clamped div perParent, 0, lp.iterationCount - 1)
            break
      else:
        for lp in tlScenario.loops:
          if lp.parentLoopId == loopId and lp.iterationCount > 0:
            let perParent = max(1, lp.iterationCount div targetCount)
            let curChild = activeIterFor(lp.loopId, lp.iterationCount)
            if (curChild div perParent) != clamped:
              activeIterByLoop[lp.loopId] = clamp(clamped * perParent, 0, lp.iterationCount - 1)
      # ALWAYS scroll the newly chosen iteration's column cleanly into view!
      # (Replaces any separate bottom horizontal scrollbar!)
      let tr = findTrack(loopId)
      tableScrollLeft = computeScrollLeftForIteration(
        tr, clamped, tableViewportPx, tableScrollLeft, timeline.totalWidthPx)
      if repaintFn != nil: repaintFn()

    proc fitLoop(targetLoopId: int) =
      ## `Fit` IS the focus operation: fits `targetLoopId`'s columns to an ideal
      ## legible column width (stretching enclosing outer loops, condensing
      ## inner/sibling loops to match the new time scaling factor).
      focusedLoopId = targetLoopId
      zoomScale = 1.0
      editingZoomLoopId = -1
      scrubbingZoomLoopId = -1
      snappedToFitFeedback = true
      # Scroll active iteration of the newly fitted loop cleanly into view!
      let nextTimeline = computeZoomableLoopTimeline(
        tlScenario.loops, focusedLoopId = targetLoopId, zoomScale = 1.0,
        viewportWidthPx = tableViewportPx, minLegiblePx = 76.0, minShrinkPx = 14.0)
      for tr in nextTimeline.tracks:
        if tr.loopId == targetLoopId:
          let act = activeIterFor(targetLoopId, tr.iterationCount)
          tableScrollLeft = computeScrollLeftForIteration(
            tr, act, tableViewportPx, 0.0, nextTimeline.totalWidthPx)
          break
      if repaintFn != nil: repaintFn()

    proc applyZoomExact(nextZ: float; snapFb: bool = false) =
      let clamped = clamp(nextZ, TimelineMinZoom, TimelineMaxZoom)
      snappedToFitFeedback = snapFb
      if abs(clamped - zoomScale) > 1e-4 or snapFb:
        zoomScale = clamped
        if repaintFn != nil: repaintFn()

    proc applyZoomDelta(factor: float) =
      editingZoomLoopId = -1
      let raw = clamp(zoomScale * factor, TimelineMinZoom, TimelineMaxZoom)
      let snap =
        if abs(ln(raw / focusedFitZoom)) <= 0.06: (focusedFitZoom, true)
        else: (raw, false)
      applyZoomExact(snap[0], snap[1])

    proc handleWheelZoom(deltaY: float) =
      if deltaY < 0.0: applyZoomDelta(1.16)
      elif deltaY > 0.0: applyZoomDelta(1.0 / 1.16)

    proc formatZoomPercent(z: float): string =
      $(int(round(z * 100.0))) & "%"

    proc buildIterationTrackDom(
        tr: TimelineLoopTrack;
        lpId, lineNum: int;
        varName: string;
        perIterValues: seq[TimelineIterValue];
        activeIter: int;
        tableOverflows: bool): dom.Element =
      let trackOverflows = tr.totalWidthPx > tableViewportPx + 2.0
      let trackScroll =
        if trackOverflows:
          clamp(tableScrollLeft, 0.0, max(0.0, tr.totalWidthPx - tableViewportPx))
        else: 0.0
      let scrollBox = fdmCreateEl("div",
        "ct-flow-loop-table-scroll ct-flow-loop-row-scroll" &
        (if trackOverflows: " is-overflowing" else: "") &
        (if trackScroll > 0.5: " is-scrolled-left" else: ""))
      fdmSetStyle(scrollBox, "left", $tableStartPx & "px")
      fdmSetStyle(scrollBox, "width", fmt"{tableViewportPx:.1f}px")
      scrollBox.setAttribute(cstring"data-scroll-left", cstring(fmt"{trackScroll:.1f}"))

      let trackEl = fdmCreateEl("div", "ct-flow-loop-cells-track tier-" & $tr.tier)
      fdmSetStyle(trackEl, "width", fmt"{tr.totalWidthPx:.1f}px")
      if trackScroll > 0.1:
        fdmSetStyle(trackEl, "transform", fmt"translateX(-{trackScroll:.1f}px)")
      trackEl.setAttribute(cstring"data-loop-id", cstring($lpId))
      trackEl.setAttribute(cstring"data-flow-var", cstring(varName))
      trackEl.setAttribute(cstring"data-loop-tier", cstring($tr.tier))

      case tr.tier
      of ttValues:
        for col in tr.columns:
          let iterIdx = col.iteration
          let isActiveCol = iterIdx == activeIter
          let v =
            if iterIdx < perIterValues.len: perIterValues[iterIdx]
            else: TimelineIterValue(name: varName)
          let (txt, isDelta) = formatIterCellText(v)
          let cellSkipped = col.branchState == tbsNotTaken and (not v.changed) and
                            v.beforeText.len > 0 and v.beforeText == v.afterText
          let cellEl = fdmCreateEl("div",
            "ct-flow-loop-val-cell" &
            (if v.changed or isDelta: " is-changed" else: "") &
            (if isActiveCol: " is-active-iter" else: "") &
            (if tr.stretched: " is-stretched-cell" else: "") &
            (if cellSkipped: " is-not-taken" else: ""))
          fdmSetStyle(cellEl, "width", fmt"{col.widthPx:.2f}px")
          cellEl.setAttribute(cstring"data-iter-idx", cstring($iterIdx))
          let valSpan = fdmCreateEl("span", "ct-flow-loop-val-text")
          # Keep stretched enclosing outer-loop values pinned inside the
          # visible viewport while scrolling inner iterations!
          if tr.stretched and trackScroll > col.xPx:
            let stickyShift = clamp(trackScroll - col.xPx, 0.0, max(0.0, col.widthPx - 76.0))
            if stickyShift > 0.5:
              fdmSetStyle(valSpan, "transform", fmt"translateX({stickyShift:.1f}px)")
          if isDelta and v.beforeText.len > 0 and v.afterText.len > 0:
            let bEl = fdmCreateEl("span", "ct-flow-val-before")
            fdmText(bEl, v.beforeText)
            let arEl = fdmCreateEl("span", "ct-flow-val-arrow")
            fdmText(arEl, "→")
            let aEl = fdmCreateEl("span", "ct-flow-val-after")
            fdmText(aEl, v.afterText)
            valSpan.appendChild(bEl)
            valSpan.appendChild(arEl)
            valSpan.appendChild(aEl)
          else:
            fdmText(valSpan, txt)
          cellEl.appendChild(valSpan)
          bindLoopIterClick(cellEl, lpId, iterIdx, setActiveIter)
          trackEl.appendChild(cellEl)
      of ttShrinked:
        for col in tr.columns:
          let iterIdx = col.iteration
          let isActiveCol = iterIdx == activeIter
          let v =
            if iterIdx < perIterValues.len: perIterValues[iterIdx]
            else: TimelineIterValue(name: varName)
          let tickCell = fdmCreateEl("div",
            "ct-flow-loop-shrink-cell" &
            (if v.changed: " is-changed" else: "") &
            (if isActiveCol: " is-active-iter" else: "") &
            (if col.branchState == tbsNotTaken: " is-not-taken"
             elif col.branchState == tbsWarning: " is-warning"
             else: ""))
          fdmSetStyle(tickCell, "width", fmt"{col.widthPx:.2f}px")
          bindLoopIterClick(tickCell, lpId, iterIdx, setActiveIter)
          trackEl.appendChild(tickCell)
      of ttContinuous:
        # Render directly from the pixel-budgeted `W` buckets negotiated by
        # `OmniscienceViewportProtocol`!
        let budget = findBudget(lpId)
        let bKey = (lpId, budget.pixelBucketCount)
        var buckets = viewportProto.bucketCache.getOrDefault(bKey, @[])
        if buckets.len == 0:
          for sp in tlScenario.loops:
            if sp.loopId == lpId:
              buckets = buildPixelBucketsFromLoop(sp, max(16, budget.pixelBucketCount))
              break
        let strip = fdmCreateEl("div", "ct-flow-loop-cont-strip")
        fdmSetStyle(strip, "width", fmt"{tr.totalWidthPx:.1f}px")
        fdmSetStyle(strip, "backgroundImage", bucketStripGradient(buckets, isLight))
        strip.setAttribute(cstring"data-pixel-buckets", cstring($buckets.len))
        if tr.parentLoopId >= 0:
          let parentTr = findTrack(tr.parentLoopId)
          for pIdx in 1 ..< parentTr.columns.len:
            let divider = fdmCreateEl("span", "ct-flow-loop-cont-divider")
            fdmSetStyle(divider, "left", fmt"{parentTr.columns[pIdx].xPx:.1f}px")
            strip.appendChild(divider)
        if activeIter >= 0 and activeIter < tr.columns.len:
          let actCol = tr.columns[activeIter]
          let needle = fdmCreateEl("span", "ct-flow-loop-active-marker")
          fdmSetStyle(needle, "left", fmt"{actCol.xPx + actCol.widthPx * 0.5:.1f}px")
          strip.appendChild(needle)
        trackEl.appendChild(strip)

      let rowCursor = fdmCreateEl("div", "ct-flow-loop-hover-cursor")
      fdmSetStyle(rowCursor, "display", "none")
      trackEl.appendChild(rowCursor)
      hoverCursors.add((lpId, rowCursor))

      bindLoopTrackEvents(
        trackEl, tlScenario.loops, timeline, lpId, lineNum, varName, tr.tier != ttValues,
        showHoverTooltip, hideHoverTooltip, fitLoop)

      scrollBox.appendChild(trackEl)
      fdmBindZoomWheel(scrollBox, handleWheelZoom)
      scrollBox

    var zones: seq[FlowZoneSpec] = @[]
    var deferredSliders: seq[tuple[node: dom.Node, loopId, maxIter, activeIter: int]] = @[]
    const HeaderZoneH = 28
    const LoopZoneTopPad = 5
    const LoopBoxH = 22
    const LoopRowGap = 4
    const LoopSubLineStride = LoopBoxH + LoopRowGap
    const LoopZoneBottomPad = 6
    let tableOverflows = timeline.totalWidthPx > tableViewportPx + 2.0

    # 1. Shipped Loop Header ViewZone directly above each `for` line (`firstLine - 1`):
    #    - Left:  Shipped `renderFlowLoopControl` (`< iteration [N] from M >`)
    #             + Always-visible `Fit` button (= focus operation; NO focus dot!)
    #             + Hover-only zoom percentage control (`< 100% >`)
    #    - Right: Shipped `noUiSlider` spanning the columns (NO fake "Batch 0" labels!)
    for lp in tlScenario.loops:
      let tr = findTrack(lp.loopId)
      let lpId = lp.loopId
      let maxIt = max(0, lp.iterationCount - 1)
      let activeIter = activeIterFor(lpId, lp.iterationCount)
      let isZoomActive = (editingZoomLoopId == lpId) or (scrubbingZoomLoopId == lpId)
      let zoneEl = fdmCreateEl("div",
        "flow-view-zone ct-flow-loop-hdr-zone" &
        (if tr.focused: " is-focused" else: "") &
        (if isZoomActive: " is-zoom-active" else: ""))
      zoneEl.setAttribute(cstring"data-loop-header-id", cstring($lpId))
      zoneEl.setAttribute(cstring"data-loop-tier", cstring($tr.tier))
      zoneEl.setAttribute(cstring"data-loop-focused", cstring(if tr.focused: "true" else: "false"))
      zoneEl.setAttribute(cstring"data-active-iter", cstring($activeIter))

      appendIndentGuidesToZone(editor, zoneEl, max(0, lp.firstLine - 1),
                               tlScenario.sourceLines, tabSize = 2)

      let srcLine =
        if lp.firstLine >= 1 and lp.firstLine <= tlScenario.sourceLines.len:
          tlScenario.sourceLines[lp.firstLine - 1]
        else: ""
      var indentCol = 0
      while indentCol < srcLine.len and srcLine[indentCol] == ' ':
        inc indentCol
      let indentPx = min(fdmGetOffsetForColumn(editor, lp.firstLine, indentCol + 1), 10.0)

      let ctrlWrap = fdmCreateEl("div", "ct-flow-loop-hdr-controls")
      fdmSetStyle(ctrlWrap, "left", fmt"{indentPx:.1f}px")

      # Closure-safe production `renderFlowLoopControl`!
      let loopCtrlNode = buildLoopControlNode(
        lp.firstLine, lpId * 100 + lp.firstLine, lpId, activeIter, maxIt, setActiveIter)
      ctrlWrap.appendChild(loopCtrlNode)

      # Always-visible `Fit` button (= focus operation; NO focus dot!)
      let zFit = fdmCreateEl("button",
        "ct-flow-zoom-fit-btn" & (if tr.focused and isAtFit: " is-focused-fit" else: ""))
      zFit.setAttribute(cstring"type", cstring"button")
      zFit.setAttribute(cstring"data-fit-loop-btn", cstring($lpId))
      zFit.setAttribute(cstring"data-zoom-action", cstring"fit")
      zFit.setAttribute(cstring"title",
        cstring"Fit this loop's columns to ideal legible width (focuses this loop)")
      fdmText(zFit, "Fit")
      bindLoopFitClick(zFit, lpId, fitLoop)
      ctrlWrap.appendChild(zFit)

      # Hover-only zoom percentage control (`< 100% >`, click to type / drag exponentially)
      let zoomHover = fdmCreateEl("div",
        "ct-flow-loop-zoom-hover" &
        (if tr.focused and (snappedToFitFeedback or isAtFit): " is-at-fit" else: ""))
      zoomHover.setAttribute(cstring"data-zoom-control", cstring($lpId))

      let zLeft = fdmCreateEl("button", "ct-flow-zoom-btn")
      zLeft.setAttribute(cstring"type", cstring"button")
      zLeft.setAttribute(cstring"title", cstring"Zoom out")
      zLeft.setAttribute(cstring"data-zoom-action", cstring"out")
      fdmText(zLeft, "‹")
      fdmBindClick(zLeft, proc() = applyZoomDelta(1.0 / 1.25))
      zoomHover.appendChild(zLeft)

      if editingZoomLoopId == lpId:
        let zInput = fdmCreateEl("input", "ct-flow-zoom-input")
        zInput.setAttribute(cstring"type", cstring"text")
        zInput.setAttribute(cstring"value", cstring(formatZoomPercent(zoomScale)))
        zInput.setAttribute(cstring"data-zoom-input", cstring"true")
        let curFit = focusedFitZoom
        fdmBindZoomInput(zInput,
          onCommit = proc(rawVal: cstring) =
            editingZoomLoopId = -1
            let parsed = parseZoomInput($rawVal, curFit)
            if parsed.ok:
              applyZoomExact(parsed.zoom, abs(parsed.zoom - curFit) <= 0.01)
            else:
              if repaintFn != nil: repaintFn(),
          onCancel = proc() =
            editingZoomLoopId = -1
            if repaintFn != nil: repaintFn())
        zoomHover.appendChild(zInput)
      else:
        let zScrub = fdmCreateEl("button",
          "ct-flow-zoom-scrub-val" & (if tr.focused and isAtFit: " is-at-fit" else: ""))
        zScrub.setAttribute(cstring"type", cstring"button")
        zScrub.setAttribute(cstring"data-zoom-scrub", cstring"true")
        zScrub.setAttribute(cstring"title",
          cstring"Drag horizontally to scrub zoom (exponential curve with Fit attractor), or click to type")
        fdmText(zScrub, formatZoomPercent(zoomScale))
        let startZ = zoomScale
        let curFitZ = focusedFitZoom
        let lid = lpId
        fdmBindZoomScrubber(zScrub,
          onScrubStart = proc() =
            scrubbingZoomLoopId = lid,
          onScrubMove = proc(dx: float) =
            let res = computeScrubZoom(startZ, dx, curFitZ)
            zoomScale = res.zoom
            snappedToFitFeedback = res.snappedToFit
            fdmClearElement(zScrub)
            fdmText(zScrub, formatZoomPercent(res.zoom))
            if res.snappedToFit: fdmAddClass(zScrub, cstring"is-at-fit")
            else: fdmRemoveClass(zScrub, cstring"is-at-fit")
            if repaintFn != nil: repaintFn(),
          onScrubEnd = proc(dx: float) =
            scrubbingZoomLoopId = -1
            let res = computeScrubZoom(startZ, dx, curFitZ)
            applyZoomExact(res.zoom, res.snappedToFit),
          onClickEdit = proc() =
            editingZoomLoopId = lid
            if repaintFn != nil: repaintFn())
        zoomHover.appendChild(zScrub)

      let zRight = fdmCreateEl("button", "ct-flow-zoom-btn")
      zRight.setAttribute(cstring"type", cstring"button")
      zRight.setAttribute(cstring"title", cstring"Zoom in")
      zRight.setAttribute(cstring"data-zoom-action", cstring"in")
      fdmText(zRight, "›")
      fdmBindClick(zRight, proc() = applyZoomDelta(1.25))
      zoomHover.appendChild(zRight)

      ctrlWrap.appendChild(zoomHover)
      zoneEl.appendChild(ctrlWrap)

      # Right side (`tableStartPx`, flush with column grid edges!):
      # Shipped `noUiSlider` spanning the loop's column area!
      let sliderHost = fdmCreateEl("div", "ct-flow-loop-hdr-slider-host")
      let sliderW = min(tr.totalWidthPx, tableViewportPx)
      fdmSetStyle(sliderHost, "left", $tableStartPx & "px")
      fdmSetStyle(sliderHost, "width", fmt"{max(120.0, sliderW):.1f}px")
      let sliderContainer = flowLoopSliderContainerDom(
        cstring(fmt"ct-omni-loop-slider-{scope}-{lpId}"), "review-loop-slider")
      let sliderTrackNode = sliderContainer.firstChild
      sliderHost.appendChild(sliderContainer)
      fdmStopMouseDown(sliderHost)
      zoneEl.appendChild(sliderHost)
      deferredSliders.add((sliderTrackNode, lpId, maxIt, activeIter))

      zones.add(FlowZoneSpec(
        afterLine: max(0, lp.firstLine - 1),
        isLoopHeader: true,
        heightPx: HeaderZoneH,
        domNode: zoneEl))

    # 2. Variable rows:
    #    - Single-variable lines (INCLUDING the `for b in 0..4`, `for i in 0..16`,
    #      and `for step in 0..48` loop variable lines directly below each slider!)
    #      render INLINE on the SAME code line!
    #    - Multi-variable lines open a ViewZone below `ln` with unbroken indent
    #      guides, right-aligned variable labels immediately before `tableStartPx`,
    #      and identical SVG T-cap wider-spaced dashed L-connectors!
    for lineLayout in plan.lines:
      let tr = findTrack(lineLayout.loopId)
      let lpId = lineLayout.loopId
      let ln = lineLayout.line
      let activeIter = activeIterFor(lpId, tr.iterationCount)

      if lineLayout.rows.len == 1:
        let row = lineLayout.rows[0]
        let varName = row.name
        let srcText =
          if ln >= 1 and ln <= tlScenario.sourceLines.len: tlScenario.sourceLines[ln - 1]
          else: ""
        let lineEndPx = fdmGetOffsetForColumn(editor, ln, srcText.len + 1)
        let chipEstW = max(float(varName.len) * (cw * 0.86) + 16.0, 28.0)
        let availGap = float(tableStartPx) - lineEndPx
        let showLabel = availGap >= chipEstW + 16.0
        let showLeader = availGap >= chipEstW + 28.0

        let hostDiv = fdmCreateEl("div", "ct-flow-loop-inline-widget-host")
        let inlineRow = fdmCreateEl("div", "ct-flow-loop-inline-row")
        fdmSetStyle(inlineRow, "width", fmt"{float(tableStartPx) + tableViewportPx:.1f}px")
        inlineRow.setAttribute(cstring"data-flow-line", cstring($ln))
        inlineRow.setAttribute(cstring"data-flow-var", cstring(varName))
        inlineRow.setAttribute(cstring"data-loop-id", cstring($lpId))
        inlineRow.setAttribute(cstring"data-inline-single-var", cstring"true")

        if showLabel:
          let labelRightPx = float(tableStartPx) - 8.0
          if showLeader:
            let leaderStart = lineEndPx + 10.0
            let leaderEnd = labelRightPx - chipEstW - 4.0
            if leaderEnd - leaderStart > 8.0:
              let leader = fdmCreateEl("span", "ct-flow-loop-inline-leader")
              fdmSetStyle(leader, "left", fmt"{leaderStart:.1f}px")
              fdmSetStyle(leader, "width", fmt"{leaderEnd - leaderStart:.1f}px")
              inlineRow.appendChild(leader)

          let lblWrap = fdmCreateEl("div", "ct-flow-loop-label-wrap")
          fdmSetStyle(lblWrap, "left", fmt"{labelRightPx:.1f}px")
          let chip = fdmCreateEl("div", "ct-omni-value ct-flow-loop-init-cell")
          let nameEl = fdmCreateEl("span", "ct-flow-loop-init-name")
          fdmText(nameEl, varName)
          chip.appendChild(nameEl)
          lblWrap.appendChild(chip)
          inlineRow.appendChild(lblWrap)

        let scrollBox = buildIterationTrackDom(
          tr, lpId, ln, varName, row.perIterationValues, activeIter, tableOverflows)
        inlineRow.appendChild(scrollBox)
        hostDiv.appendChild(inlineRow)

        let wid = udContentWidget(cstring(fmt"ct-flow-loop-inline-{scope}-{ln}"),
                                  hostDiv, ln)
        editor.udAddContentWidget(wid)
        contentWidgets.add(wid)
      else:
        let zoneH = LoopZoneTopPad + lineLayout.rows.len * LoopSubLineStride - LoopRowGap + LoopZoneBottomPad
        let zoneEl = fdmCreateEl("div", "flow-view-zone ct-flow-ml-zone ct-flow-loop-var-zone")
        zoneEl.setAttribute(cstring"data-flow-line", cstring($ln))
        zoneEl.setAttribute(cstring"data-loop-id", cstring($lpId))
        zoneEl.setAttribute(cstring"data-flow-var-count", cstring($lineLayout.rows.len))

        appendIndentGuidesToZone(editor, zoneEl, ln, tlScenario.sourceLines, tabSize = 2)

        for row in lineLayout.rows:
          let varName = row.name
          let topPx = LoopZoneTopPad + row.rowIndex * LoopSubLineStride
          let subEl = fdmCreateEl("div", "ct-flow-ml-subline ct-flow-loop-var-subline")
          subEl.setAttribute(cstring"data-flow-line", cstring($ln))
          subEl.setAttribute(cstring"data-flow-var", cstring(varName))
          subEl.setAttribute(cstring"data-flow-row-index", cstring($row.rowIndex))
          subEl.setAttribute(cstring"data-flow-target-col", cstring($row.targetCol))
          subEl.setAttribute(cstring"data-loop-id", cstring($lpId))
          fdmSetStyle(subEl, "top", $topPx & "px")
          fdmSetStyle(subEl, "height", $LoopBoxH & "px")

          let labelRightPx = float(tableStartPx) - 8.0
          let chipEstW = max(float(varName.len) * (cw * 0.86) + 16.0, 28.0)

          # Identical SVG T-cap + wider-spaced dimmer dashed L-connector
          # starting right from the middle of the first letter (`varX + cw * 0.5`)!
          if row.foundInSource:
            let varX = fdmGetOffsetForColumn(editor, ln, row.targetCol + 1)
            let stemX = varX + cw * 0.5
            let rowCenterY = float(topPx) + float(LoopBoxH) * 0.5
            let elbowEnd = labelRightPx - chipEstW - 4.0
            zoneEl.appendChild(buildElbowTConnectorSvg(
              stemX, elbowEnd, 2.0, rowCenterY, varName, row.rowIndex))

          let lblWrap = fdmCreateEl("div", "ct-flow-loop-label-wrap")
          fdmSetStyle(lblWrap, "left", fmt"{labelRightPx:.1f}px")
          lblWrap.setAttribute(cstring"data-flow-var", cstring(varName))
          lblWrap.setAttribute(cstring"data-flow-row-index", cstring($row.rowIndex))

          let initChip = fdmCreateEl("div", "ct-omni-value ct-flow-loop-init-cell")
          let initName = fdmCreateEl("span", "ct-flow-loop-init-name")
          fdmText(initName, varName)
          initChip.appendChild(initName)
          lblWrap.appendChild(initChip)
          subEl.appendChild(lblWrap)

          let scrollBox = buildIterationTrackDom(
            tr, lpId, ln, varName, row.perIterationValues, activeIter, tableOverflows)
          subEl.appendChild(scrollBox)
          zoneEl.appendChild(subEl)

        zones.add(FlowZoneSpec(
          afterLine: ln,
          isLoopHeader: false,
          heightPx: zoneH,
          domNode: zoneEl))

    zones.sort(proc(a, b: FlowZoneSpec): int =
      let c = cmp(a.afterLine, b.afterLine)
      if c != 0: c else: cmp(ord(a.isLoopHeader), ord(b.isLoopHeader)))

    addZonesBatched(zones)

    # Mount real `noUiSlider` on each loop header (closure-safe!) after zones are in DOM.
    for entry in deferredSliders:
      activeSliderNodes.add(entry.node)
      attachDeferredLoopSlider(entry.node, entry.loopId, entry.maxIter, entry.activeIter, setActiveIter)

  # -------------------------------------------------------------------------
  # Master Repaint
  # -------------------------------------------------------------------------
  proc repaint() =
    if disposed or editor.isNil: return
    let isLoop = currentMode == odmLoopTimeline
    let wantSource =
      if isLoop: tlScenario.sourceLines.join("\n")
      else: scenarioSourceText(dispScenario)
    let wantStopLine =
      if isLoop: tlScenario.stopLine else: dispScenario.stopLine

    clearOverlays()
    if wantSource != lastPaintedSource:
      editor.udSetValue(cstring(wantSource))
      lastPaintedSource = wantSource
      let sl = wantStopLine
      editor.udUpdateOptions(js{
        lineNumbers: (proc(line: int): cstring =
          editorGutterLineHtml(cstring($line), executionLine = line == sl))
      })

    applyBaseDecorations(wantStopLine, isLoop)

    case currentMode
    of odmDefault: renderDefaultMode()
    of odmMultiline: renderMultilineMode()
    of odmInline: renderInlineMode()
    of odmLoopTimeline: renderLoopTimelineMode()

    if not sharedEd.isNil:
      sharedEd.render()

  repaintFn = repaint

  fdmBindInlinePopoverClick(cast[dom.Node](host), proc(key: cstring; x, y: float) =
    let k = $key
    if truncatedInlayMap.hasKey(k):
      showPopover(truncatedInlayMap[k], x, y))

  # Boot EITHER production Monaco OR production SharedEditor!
  proc bootEditor() =
    if disposed: return
    let theme = monacoThemeFor(hooks.storyAppTheme())
    let language = editorLanguageForPath(initPath, "rust")
    let initSource =
      if currentMode == odmLoopTimeline: tlScenario.sourceLines.join("\n")
      else: scenarioSourceText(dispScenario)
    lastPaintedSource = initSource
    let stopLn = initStopLine

    if backend == ebkSharedEditor:
      let options = js{
        value: cstring(initSource),
        language: cstring(language),
        readOnly: true,
        theme: cstring(theme),
        tabSize: 2,
        fontSize: DefaultEditorFontSize,
        lineHeight: 24,
        fontFamily: cstring(CodeFontFamily),
        renderLineHighlight: cstring"none",
        folding: false,
        glyphMargin: false,
        guides: js{ indentation: true },
        lineNumbersMinChars: 4,
        lineDecorationsWidth: lineDecorationsWidthPx(DefaultEditorFontSize),
        lineNumbers: (proc(line: int): cstring =
          editorGutterLineHtml(cstring($line), executionLine = line == stopLn)),
      }
      sharedEd = sharedSurfaceIn(
        cast[JsObject](host), options, initPath,
        DefaultEditorFontSize, CodeFontFamily, not fdmIsLightTheme())
      let stopOff = sharedEd.lineStartOffset(max(0, stopLn - 1))
      sharedEd.setSelectionOffsets(stopOff, stopOff)
      editor = cast[MonacoEditor](facadeOf(sharedEd))
      sharedEd.render()
    else:
      try:
        defineCodeTracerMonacoThemes()
      except:
        discard
      hooks.setMonacoTheme(cstring(theme))
      model = udCreateModel(cstring(initSource), cstring(language))
      let options = js{
        model: model,
        readOnly: true,
        domReadOnly: true,
        theme: cstring(theme),
        automaticLayout: true,
        folding: false,
        tabSize: 2,
        insertSpaces: true,
        fontSize: DefaultEditorFontSize,
        lineHeight: 24,
        fontFamily: cstring(CodeFontFamily),
        fontLigatures: true,
        minimap: js{ enabled: false },
        stickyScroll: js{ enabled: false },
        renderLineHighlight: cstring"none",
        glyphMargin: false,
        scrollBeyondLastLine: false,
        smoothScrolling: false,
        renderOverviewRuler: false,
        overviewRulerBorder: false,
        overviewRulerLanes: 0,
        hideCursorInOverviewRuler: true,
        contextmenu: false,
        padding: js{ top: 8, bottom: 20 },
        lineNumbersMinChars: 4,
        lineDecorationsWidth: lineDecorationsWidthPx(DefaultEditorFontSize),
        lineNumbers: (proc(line: int): cstring =
          editorGutterLineHtml(cstring($line), executionLine = line == stopLn)),
      }
      editor = fdmCreateEditor(host, options)
      fdmSetModelTabSize(editor, 2)

    lastPaintedWidth = int(fdmMeasureEditorWidth(cast[dom.Element](host)))

    layoutDisposable = fdmOnDidLayoutChange(editor, proc() =
      if disposed or editor.isNil: return
      let curW = int(fdmMeasureEditorWidth(cast[dom.Element](host)))
      if abs(curW - lastPaintedWidth) >= 12:
        lastPaintedWidth = curW
        if resizeTimerId != 0: fdmClearTimeout(resizeTimerId)
        resizeTimerId = fdmSetTimeout(proc() =
          resizeTimerId = 0
          if not disposed: repaint(), 60))

    themeDisposable = fdmObserveTheme(proc() =
      if disposed or editor.isNil: return
      let nextTheme = monacoThemeFor(hooks.storyAppTheme())
      if not sharedEd.isNil:
        sharedEd.setDarkTheme(not fdmIsLightTheme())
      else:
        hooks.setMonacoTheme(cstring(nextTheme))
      if currentMode == odmLoopTimeline:
        repaint())

    discard fdmSetTimeout(proc() =
      if disposed: return
      repaint()
      hooks.afterNextFrame(proc() =
        if not disposed:
          isonim_dom.removeAttribute(host, cstring"data-story-pending")), 0)

  if backend == ebkSharedEditor:
    hooks.whenFontsLoaded(DefaultEditorFontSize, cstring(CodeFontFamily), bootEditor)
  else:
    hooks.whenMonacoLoaded(proc() = hooks.whenFontsLoaded(
      DefaultEditorFontSize, cstring(CodeFontFamily), bootEditor))

  return proc() =
    disposed = true
    if resizeTimerId != 0: fdmClearTimeout(resizeTimerId)
    if backfillTimerId != 0: fdmClearTimeout(backfillTimerId)
    fdmDisposeHandle(layoutDisposable)
    fdmDisposeHandle(themeDisposable)
    clearOverlays()
    if not editor.isNil: fdmDisposeEditor(editor)
    if not model.isNil: udDisposeModel(model)
    editorVm.dispose()
    container.innerHTML = ""
