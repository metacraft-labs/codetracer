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

import std/[algorithm, dom, jsffi, math, options, sets, strformat, strutils, tables]
import isonim/viewmodel
import isonim/web/web_renderer
import isonim/web/dom_api as isonim_dom

import ../lib/[monaco_appearance, monaco_lib]
import ../stories/flow_display_modes_stories
import ../view_vocabulary/editor_replay_classes
from ../view_vocabulary/markdown_text import markdownText
import ../viewmodel/store/replay_data_store
from ../viewmodel/viewmodels/diff_document import editorLanguageForPath
import ../viewmodel/viewmodels/[editor_gutter_lanes, editor_vm, flow_layout,
                                omniscience_options, omniscience_viewport_protocol]
export omniscience_options
import ../viewmodel/views/[isonim_editor_view, isonim_flow_inline_view]
import ../viewmodel/views/tab_list_a11y
import ./[editor_surface, flow_loop_slider, flow_value_change_tracker,
          review_diff_editor, shared_editor, shared_editor_facade]

type
  EditorBackendKind* = enum
    ebkMonaco
    ebkSharedEditor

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
    ownerLine: int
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

proc fdmGetOffsetForColumn*(editor: MonacoEditor; line, col: int): float {.importjs: """
  (function(e, ln, col) {
    if (!e || typeof e.getOffsetForColumn !== 'function') return 0;
    var model = e.getModel && e.getModel();
    if (!model) return 0;
    var maxLine = model.getLineCount();
    if (ln < 1 || ln > maxLine) return 0;
    var maxCol = model.getLineMaxColumn(ln);
    var safeCol = col < 1 ? 1 : (col > maxCol ? maxCol : col);
    var measured = Number(e.getOffsetForColumn(ln, safeCol));
    if (isFinite(measured) && (measured > 0 || (safeCol <= 1 && measured === 0))) {
      return measured;
    }
    // Monaco virtualizes lines outside the current viewport and returns -1 from
    // `getOffsetForColumn` for off-screen lines (such as a second diff hunk).
    // Fall back to exact visual column width using Monaco's live fontInfo.
    if (safeCol <= 1) return 0;
    var cw = 8.4;
    try {
      var fontInfo = e.getOption && typeof monaco !== 'undefined' && monaco.editor && monaco.editor.EditorOption
        ? e.getOption(monaco.editor.EditorOption.fontInfo)
        : null;
      if (fontInfo && fontInfo.typicalHalfwidthCharacterWidth > 0) {
        cw = fontInfo.typicalHalfwidthCharacterWidth;
      }
    } catch (_) {}
    var lineText = typeof model.getLineContent === 'function' ? (model.getLineContent(ln) || '') : '';
    var tabSize = 4;
    try {
      var mOpts = typeof model.getOptions === 'function' ? model.getOptions() : null;
      if (mOpts && mOpts.tabSize > 0) tabSize = mOpts.tabSize;
    } catch (_) {}
    var visCol = 0;
    var limit = Math.min(safeCol - 1, lineText.length);
    for (var ci = 0; ci < limit; ci++) {
      if (lineText.charCodeAt(ci) === 9) {
        visCol += tabSize - (visCol % tabSize);
      } else {
        visCol += 1;
      }
    }
    return visCol * cw;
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
    el.addEventListener('keydown', function(e) { e.stopPropagation(); });
    el.addEventListener('keyup', function(e) { e.stopPropagation(); });
    el.addEventListener('keypress', function(e) { e.stopPropagation(); });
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
# Refined Architectural Hairline Connectors (Multiline & Zoomable Loop Timeline)
# ---------------------------------------------------------------------------

proc buildVerticalTConnectorSvg(xPx: float; topY, bottomY: float;
                                varName: string; rowIndex: int): dom.Element =
  ## Crisp, quiet 1px solid vertical hairline guide dropping straight from
  ## beneath the variable token (`xPx`) to the top edge of its value chip
  ## (`bottomY`), anchored by a whisper-subtle 1.5px circular origin node.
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

  let dot = fdmCreateSvgEl("circle")
  dot.setAttribute(cstring"class", cstring"ct-omni-connector-dot")
  dot.setAttribute(cstring"cx", cstring"5")
  dot.setAttribute(cstring"cy", cstring"2")
  dot.setAttribute(cstring"r", cstring"1.5")
  svg.appendChild(dot)

  let stem = fdmCreateSvgEl("line")
  stem.setAttribute(cstring"class", cstring"ct-omni-connector-path")
  stem.setAttribute(cstring"x1", cstring"5")
  stem.setAttribute(cstring"y1", cstring"3.5")
  stem.setAttribute(cstring"x2", cstring"5")
  stem.setAttribute(cstring"y2", cstring(fmt"{h:.1f}"))
  svg.appendChild(stem)
  svg

const ConnectorLabelGapPx* = 8.0

func estimateLabelPillWidth*(varName: string; cw: float): float =
  ## Tight pre-mount estimate matching `.ct-flow-loop-init-cell` (`0.72rem` mono
  ## + `14px` horizontal padding, `min-width: 24px`). Exact post-mount DOM
  ## alignment is then enforced by `fdmSyncConnectorEndpoints`.
  max(float(varName.len) * (cw * 0.78) + 14.0, 24.0)

proc buildElbowTConnectorSvg*(stemX, endX, topY, turnY: float;
                              varName: string; rowIndex: int): dom.Element =
  ## Matching 1px continuous hairline L-guide with a silky 6px rounded elbow
  ## connecting the variable token (`stemX`) to its right-aligned label chip
  ## (`endX`) in Zoomable Loop Timeline multi-variable rows.
  let w = max(8.0, endX - stemX)
  let h = max(6.0, turnY - topY)
  let r = min(6.0, min(w * 0.45, h * 0.45))
  let svg = fdmCreateSvgEl("svg")
  svg.setAttribute(cstring"class", cstring"ct-omni-connector-svg")
  svg.setAttribute(cstring"aria-hidden", cstring"true")
  svg.setAttribute(cstring"data-connector-var", cstring(varName))
  svg.setAttribute(cstring"data-connector-row", cstring($rowIndex))
  svg.setAttribute(cstring"data-stem-x", cstring(fmt"{stemX:.3f}"))
  svg.setAttribute(cstring"data-top-y", cstring(fmt"{topY:.3f}"))
  svg.setAttribute(cstring"data-turn-y", cstring(fmt"{turnY:.3f}"))
  fdmSetStyle(svg, "left", fmt"{stemX - 5.0:.1f}px")
  fdmSetStyle(svg, "top", fmt"{topY:.1f}px")
  svg.setAttribute(cstring"width", cstring($int(ceil(w + 8.0))))
  svg.setAttribute(cstring"height", cstring($int(ceil(h + 4.0))))

  let dot = fdmCreateSvgEl("circle")
  dot.setAttribute(cstring"class", cstring"ct-omni-connector-dot")
  dot.setAttribute(cstring"cx", cstring"5")
  dot.setAttribute(cstring"cy", cstring"2")
  dot.setAttribute(cstring"r", cstring"1.5")
  svg.appendChild(dot)

  let path = fdmCreateSvgEl("path")
  path.setAttribute(cstring"class", cstring"ct-omni-connector-path")
  let sx = 5.0
  let ex = 5.0 + w
  let d = fmt"M {sx:.1f} 3.5 L {sx:.1f} {h - r:.1f} Q {sx:.1f} {h:.1f} {sx + r:.1f} {h:.1f} L {ex:.1f} {h:.1f}"
  path.setAttribute(cstring"d", cstring(d))
  svg.appendChild(path)
  svg

proc fdmSyncConnectorEndpoints*(root: dom.Element; gapPx: float) {.importjs: """
  (function(root, gapPx) {
    if (!root) return;
    // Two passes: every position is read first, then every leader and
    // connector is written. Reading a position after a write makes the
    // browser lay the page out again, and doing that once per row cost the
    // editor's Timeline ~190 ms a redraw; this lays it out once.
    var writes = [];
    var rows = root.querySelectorAll('.ct-flow-loop-inline-row');
    for (var i = 0; i < rows.length; i++) {
      var row = rows[i];
      var leader = row.querySelector('.ct-flow-loop-inline-leader');
      var pill = row.querySelector('.ct-flow-loop-init-cell');
      if (!leader || !pill) continue;
      var pr = pill.getBoundingClientRect();
      if (pr.width <= 0) continue;
      var rr = row.getBoundingClientRect();
      var leaderStart = parseFloat(leader.getAttribute('data-leader-start') || '0');
      writes.push({ leader: leader, w: pr.left - rr.left - gapPx - leaderStart });
    }
    var zones = root.querySelectorAll('.ct-flow-ml-zone');
    for (var z = 0; z < zones.length; z++) {
      var zone = zones[z];
      var zr = zone.getBoundingClientRect();
      if (zr.width <= 0) continue;
      var svgs = zone.querySelectorAll('svg.ct-omni-connector-svg');
      var subs = zone.querySelectorAll('.ct-flow-loop-var-subline');
      for (var s = 0; s < subs.length; s++) {
        var sub = subs[s];
        var pill = sub.querySelector('.ct-flow-loop-init-cell');
        if (!pill) continue;
        var pr = pill.getBoundingClientRect();
        if (pr.width <= 0) continue;
        var v = sub.getAttribute('data-flow-var');
        var ri = sub.getAttribute('data-flow-row-index');
        var svg = null;
        for (var k = 0; k < svgs.length; k++) {
          if (svgs[k].getAttribute('data-connector-var') === v &&
              svgs[k].getAttribute('data-connector-row') === ri) {
            svg = svgs[k];
            break;
          }
        }
        if (!svg) continue;
        writes.push({ svg: svg, endX: pr.left - zr.left - gapPx });
      }
    }
    for (var n = 0; n < writes.length; n++) {
      var wr = writes[n];
      if (wr.leader) {
        if (wr.w > 4) {
          wr.leader.style.display = '';
          wr.leader.style.width = wr.w.toFixed(1) + 'px';
        } else {
          wr.leader.style.display = 'none';
        }
        continue;
      }
      var svg = wr.svg;
      var stemX = parseFloat(svg.getAttribute('data-stem-x') || 'NaN');
      var topY = parseFloat(svg.getAttribute('data-top-y') || 'NaN');
      var turnY = parseFloat(svg.getAttribute('data-turn-y') || 'NaN');
      if (isNaN(stemX) || isNaN(topY) || isNaN(turnY)) continue;
      var w = Math.max(8, wr.endX - stemX);
      var h = Math.max(6, turnY - topY);
      var r = Math.min(6, Math.min(w * 0.45, h * 0.45));
      svg.setAttribute('width', String(Math.ceil(w + 8)));
      var path = svg.querySelector('path.ct-omni-connector-path');
      if (path) {
        var sx = 5.0;
        var ex = 5.0 + w;
        var d = 'M ' + sx.toFixed(1) + ' 3.5 L ' + sx.toFixed(1) + ' ' + (h - r).toFixed(1) +
                ' Q ' + sx.toFixed(1) + ' ' + h.toFixed(1) + ' ' + (sx + r).toFixed(1) + ' ' + h.toFixed(1) +
                ' L ' + ex.toFixed(1) + ' ' + h.toFixed(1);
        path.setAttribute('d', d);
      }
    }
  })(#, #)
""".}

proc fdmOnDidScrollChange*(editor: MonacoEditor; cb: proc()): JsObject {.importjs: """
  (function(e, cb) {
    if (!e || typeof e.onDidScrollChange !== 'function') return { dispose: function(){} };
    return e.onDidScrollChange(function() { cb(); });
  })(#, #)
""".}

proc fdmRequestAnimFrame*(cb: proc()) {.importjs: """
  (function(cb) {
    if (typeof requestAnimationFrame === 'function') requestAnimationFrame(function() { cb(); });
    else setTimeout(cb, 16);
  })(#)
""".}

proc fdmPerfNow(): float {.importjs: "(typeof performance !== 'undefined' && performance.now ? performance.now() : Date.now())".}

proc fdmScheduleValueChangePulse*(el: dom.Element; cls: cstring; elapsedMs: float = 0.0) {.importjs: """
  (function(el, c, elapsed) {
    if (!el) return;
    var dur = 950;
    var scheduledAt = (typeof performance !== 'undefined' && performance.now)
      ? performance.now() : Date.now();
    var start = function() {
      if (!el || !el.isConnected) return;
      var nowTs = (typeof performance !== 'undefined' && performance.now)
        ? performance.now() : Date.now();
      var curElapsed = elapsed > 0
        ? elapsed + Math.max(0, nowTs - scheduledAt)
        : 0;
      if (curElapsed >= dur) return;
      try { el.classList.remove(c); } catch (e) {}
      try {
        if (curElapsed > 0) {
          el.style.animationDelay = '-' + Math.round(curElapsed) + 'ms';
        } else {
          el.style.removeProperty('animation-delay');
        }
      } catch (e) {}
      try { void el.offsetWidth; } catch (e) {}
      try { el.classList.add(c); } catch (e) {}
      var done = false;
      var clear = function() {
        if (done) return;
        done = true;
        try { el.classList.remove(c); } catch (e) {}
        try { el.style.removeProperty('animation-delay'); } catch (e) {}
      };
      var onAnimEnd = function(ev) {
        if (ev && ev.target && ev.target !== el) return;
        clear();
      };
      try { el.addEventListener('animationend', onAnimEnd); } catch (e) {}
      var cleanup = function() {
        try { el.removeEventListener('animationend', onAnimEnd); } catch (e) {}
        clear();
      };
      var fallbackMs = Math.max(150, Math.ceil(dur - curElapsed) + 250);
      try {
        setTimeout(function() {
          try {
            if (el.getAnimations && el.getAnimations().some(function(a) {
              return (a.animationName === 'ct-omni-value-flash' ||
                      a.animationName === 'ct-omni-value-flash-added') &&
                (a.playState === 'running' || a.playState === 'paused');
            })) return;
          } catch (e) {}
          cleanup();
        }, fallbackMs);
      } catch (e) {}
    };
    if (typeof requestAnimationFrame === 'function') {
      requestAnimationFrame(start);
    } else {
      start();
    }
  })(#, #, #)
""".}

proc fdmOnDidChangeHiddenAreas(editor: MonacoEditor; cb: proc()): JsObject {.importjs: """
  (function(e, cb) {
    if (!e) return { dispose: function(){} };
    if (typeof e.onDidChangeHiddenAreas === 'function') {
      return e.onDidChangeHiddenAreas(function() { cb(); });
    }
    return { dispose: function(){} };
  })(#, #)
""".}

proc fdmGetHiddenLineArray(editor: MonacoEditor): JsObject {.importjs: """
  (function(e) {
    var out = [];
    if (!e) return out;
    var areas = null;
    try {
      if (typeof e.getHiddenAreas === 'function') {
        areas = e.getHiddenAreas();
      } else if (typeof e._getViewModel === 'function') {
        var vm = e._getViewModel();
        if (vm && typeof vm.getHiddenAreas === 'function') {
          areas = vm.getHiddenAreas();
        }
      }
    } catch (_) {}
    if ((!areas || !areas.length) && typeof e.getContribution === 'function') {
      try {
        var fc = e.getContribution('editor.contrib.folding');
        var fm = fc && (fc.foldingModel || fc._foldingModel);
        var regions = fm && fm.regions;
        if (regions && typeof regions.length === 'number') {
          areas = [];
          for (var i = 0; i < regions.length; i++) {
            if (regions.isCollapsed(i)) {
              var s = regions.getStartLineNumber(i) + 1;
              var en = regions.getEndLineNumber(i);
              if (en >= s) areas.push({ startLineNumber: s, endLineNumber: en });
            }
          }
        }
      } catch (_) {}
    }
    if (areas && areas.length) {
      for (var j = 0; j < areas.length; j++) {
        var r = areas[j];
        var sLn = r.startLineNumber | 0;
        var eLn = r.endLineNumber | 0;
        for (var ln = sLn; ln <= eLn; ln++) out.push(ln);
      }
    }
    return out;
  })(#)
""".}

proc fdmHiddenLines(editor: MonacoEditor): HashSet[int] =
  result = initHashSet[int]()
  if editor.isNil: return
  let arr = fdmGetHiddenLineArray(editor)
  var n = 0
  {.emit: [n, " = (", arr, " && ", arr, ".length) ? ", arr, ".length : 0;"].}
  for i in 0 ..< n:
    var ln = 0
    {.emit: [ln, " = ", arr, "[", i, "] | 0;"].}
    if ln > 0:
      result.incl(ln)

# ---------------------------------------------------------------------------
# Proportional active vs inactive (non-taken branch) condensed strip gradient
# ---------------------------------------------------------------------------

proc variableActivityStripGradient(perIterValues: seq[TimelineIterValue];
                                   iterCount: int;
                                   totalWidthPx: float;
                                   isLight: bool): string =
  ## Render a proportional condensed `ttContinuous` strip for ONE variable row:
  ## - Every iteration `k` spans its exact proportional slice `[k/N .. (k+1)/N]`.
  ## - Active iterations (variable executed and recorded a value) render in a
  ##   calm, uniform filled cell tone (with subtle proportional cell dividers
  ##   whenever cells are wide enough to distinguish cleanly).
  ## - Inactive / missing iterations (e.g. inside a non-taken `if` branch)
  ##   render as hollow recessed troughs so execution sparsity reads at a glance.
  let n = max(1, iterCount)
  let colW = totalWidthPx / float(n)
  let activeFill =
    if isLight: "rgba(100, 96, 90, 0.25)"
    else: "rgba(156, 163, 175, 0.26)"
  let activeBorder =
    if isLight: "rgba(0, 0, 0, 0.12)"
    else: "rgba(255, 255, 255, 0.09)"
  let inactiveFill =
    if isLight: "rgba(235, 233, 229, 0.94)"
    else: "rgba(18, 18, 18, 0.88)"
  let showCellSeam = colW >= 4.0
  let seamPct = if totalWidthPx > 1.0: min((1.0 / totalWidthPx) * 100.0, (100.0 / float(n)) * 0.22) else: 0.0

  var stops: seq[string] = @[]
  for i in 0 ..< n:
    let p0 = (float(i) * 100.0) / float(n)
    let p1 = (float(i + 1) * 100.0) / float(n)
    let isActive = i < perIterValues.len and hasRecordedValue(perIterValues[i])
    if isActive:
      if showCellSeam and i + 1 < n and (p1 - p0) > seamPct * 2.0:
        let pSeam = p1 - seamPct
        stops.add(fmt"{activeFill} {p0:.3f}%, {activeFill} {pSeam:.3f}%")
        stops.add(fmt"{activeBorder} {pSeam:.3f}%, {activeBorder} {p1:.3f}%")
      else:
        stops.add(fmt"{activeFill} {p0:.3f}%, {activeFill} {p1:.3f}%")
    else:
      stops.add(fmt"{inactiveFill} {p0:.3f}%, {inactiveFill} {p1:.3f}%")
  "linear-gradient(to right, " & stops.join(", ") & ")"

proc formatIterCellText(v: TimelineIterValue): tuple[text: string, isDelta: bool] =
  if v.beforeText.len > 0 and v.afterText.len > 0 and v.beforeText != v.afterText:
    (text: v.beforeText & " => " & v.afterText, isDelta: true)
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
  if tooltip.len > 0:
    result.setAttribute(cstring"title", cstring(tooltip))

# ---------------------------------------------------------------------------
# Per-Editor Multi-Modification Omniscience Right-Click Context Menu
# ---------------------------------------------------------------------------

proc fdmBindContextMenu(surface: dom.Element;
                        onOpen: proc(clientX, clientY: float)): JsObject {.importjs: """
  (function(el, onOpen) {
    if (!el) return { dispose: function(){} };
    var fn = function(e) {
      e.preventDefault();
      e.stopPropagation();
      onOpen(e.clientX, e.clientY);
    };
    el.addEventListener('contextmenu', fn, true);
    return {
      dispose: function() { el.removeEventListener('contextmenu', fn, true); }
    };
  })(#, #)
""".}

proc fdmBindMenuDismiss(menuEl: dom.Element;
                        onClose: proc()): JsObject {.importjs: """
  (function(menu, onClose) {
    if (!menu) return { dispose: function(){} };
    var onDown = function(e) {
      if (menu.hasAttribute('hidden')) return;
      if (e.target && menu.contains(e.target)) return;
      onClose();
    };
    var onKey = function(e) {
      if (menu.hasAttribute('hidden')) return;
      if (e.key === 'Escape') {
        e.preventDefault();
        e.stopPropagation();
        onClose();
      }
    };
    document.addEventListener('mousedown', onDown, true);
    window.addEventListener('keydown', onKey, true);
    return {
      dispose: function() {
        document.removeEventListener('mousedown', onDown, true);
        window.removeEventListener('keydown', onKey, true);
      }
    };
  })(#, #)
""".}

proc fdmPositionContextMenu(menuEl, surfaceRoot: dom.Element;
                            clientX, clientY: float;
                            isLocalCoords: bool) {.importjs: """
  (function(el, root, cx, cy, isLocal) {
    if (!el || !root) return;
    var rr = root.getBoundingClientRect();
    var x = isLocal ? cx : (cx - rr.left);
    var y = isLocal ? cy : (cy - rr.top);
    var ew = el.offsetWidth || 236;
    var eh = el.offsetHeight || 280;
    if (x + ew > rr.width - 8) x = Math.max(8, rr.width - ew - 8);
    if (y + eh > rr.height - 8) y = Math.max(8, rr.height - eh - 8);
    if (x < 8) x = 8;
    if (y < 8) y = 8;
    el.style.left = Math.round(x) + 'px';
    el.style.top = Math.round(y) + 'px';
  })(#, #, #, #, #)
""".}

proc fdmMenuActionKey(spec: OmniscienceMenuItemSpec): string =
  case spec.kind
  of omaHeader: "header"
  of omaSeparator: "separator"
  of omaSetDisplayMode:
    case spec.displayMode
    of odmDefault: "mode-default"
    of odmInline: "mode-inline"
    of odmTimeline: "mode-timeline"
  of omaSetValueFilter:
    case spec.valueFilter
    of fvdfBefore: "filter-before"
    of fvdfAfter: "filter-after"
    of fvdfBeforeAndAfter: "filter-both"
  of omaToggleLabelAlignment: "toggle-label-alignment"
  of omaSetAsDefault: "set-as-default"

proc bindCtxMenuAction(el: dom.Node;
                       spec: OmniscienceMenuItemSpec;
                       onPick: proc(s: OmniscienceMenuItemSpec)) =
  fdmBindClick(el, proc() = onPick(spec))

proc attachOmniscienceContextMenu*(
    surface: dom.Element;
    getOptions: proc(): OmniscienceEditorOptions;
    setOptions: proc(opts: OmniscienceEditorOptions);
    includeModeSelector: bool;
    onChanged: proc()): tuple[openAtLocal: proc(x, y: float), dispose: proc()] =
  ## Attach the per-editor multi-modification Omniscience right-click menu to
  ## `surface`. Every option applies ONLY to this editor and keeps the menu
  ## open across multiple edits until the user clicks outside or presses `Esc`.
  ## Choosing `Set as Default` promotes this editor's current options to become
  ## the defaults for newly opened editors.
  ##
  ## ONE MENU (D-109): the rows, headers and dividers carry the app menu's own
  ## classes (`ct-menu-item`, `ct-menu-item-label`, `ct-menu-item-sublabel`,
  ## `ct-menu-section-header`, `ct-menu-separator`), so this menu and the code
  ## editor's (`renderer.showContextMenu`) are drawn by the same rules: 14px
  ## text, 36px rows, the shared menu surface. The shortcut wording is the
  ## short one in both (`ui/editor.nim`, `headless_app/pane_clicks.nim`).
  let menuEl = fdmCreateEl("div", "ct-omni-context-menu")
  menuEl.setAttribute(cstring"role", cstring"menu")
  menuEl.setAttribute(cstring"data-omni-context-menu", cstring"true")
  menuEl.setAttribute(cstring"hidden", cstring"hidden")
  fdmStopMouseDown(menuEl)
  surface.appendChild(menuEl)

  var justSavedDefault = false
  var renderMenu: proc() = nil

  proc closeMenu() =
    menuEl.setAttribute(cstring"hidden", cstring"hidden")
    justSavedDefault = false

  proc handleAction(spec: OmniscienceMenuItemSpec) =
    var opts = getOptions()
    if spec.kind == omaSetAsDefault:
      saveDefaultOmniscienceOptions(opts)
      justSavedDefault = true
      if renderMenu != nil: renderMenu()
      return
    let changed = applyMenuAction(opts, globalOmniscienceRegistry, spec)
    justSavedDefault = false
    if changed:
      setOptions(opts)
      onChanged()
    # Keep the menu open and refresh checkmarks/hints in place!
    if renderMenu != nil: renderMenu()

  renderMenu = proc() =
    fdmClearElement(menuEl)
    # Existing CodeTracer Replay/Debug editor context menu actions (matching
    # `src/frontend/ui/editor.nim:createContextMenuItems`), with the
    # multi-modification Omniscience section integrated cleanly beneath them.
    const EditorActionGroups = [
      @[
        ("copy", "Copy", ""),
        ("jump-line", "Jump to line", "Ctrl+Click"),
        ("run-to-cursor", "Run to Cursor", "Ctrl+F10"),
        ("jump-backward", "Jump backward to line", ""),
        ("jump-call", "Jump to call", "Ctrl+Alt+Click"),
      ],
      @[
        ("add-breakpoint", "Add breakpoint", "Click gutter"),
        ("add-inline-bp", "Add Inline Breakpoint", "Shift+F9"),
        ("add-tracepoint", "Add tracepoint", "Enter"),
        ("add-scratchpad", "Add value to scratchpad", ""),
      ],
    ]
    # No divider between the two groups: the code editor's menu has none there
    # (D-109, one menu).
    for grp in EditorActionGroups:
      for entry in grp:
        let (actId, actLabel, actHint) = entry
        let btn = fdmCreateEl("button", "ct-omni-ctx-item ct-menu-item is-editor-action")
        btn.setAttribute(cstring"type", cstring"button")
        btn.setAttribute(cstring"role", cstring"menuitem")
        btn.setAttribute(cstring"data-editor-action", cstring(actId))
        let left = fdmCreateEl("span", "ct-omni-ctx-left")
        let spacer = fdmCreateEl("span", "ct-omni-ctx-check")
        left.appendChild(spacer)
        let lbl = fdmCreateEl("span", "ct-menu-item-label")
        fdmText(lbl, actLabel)
        left.appendChild(lbl)
        btn.appendChild(left)
        if actHint.len > 0:
          let hEl = fdmCreateEl("span", "ct-omni-ctx-hint ct-menu-item-sublabel")
          fdmText(hEl, actHint)
          btn.appendChild(hEl)
        fdmBindClick(btn, proc() = closeMenu())
        menuEl.appendChild(btn)

    let omniTopSep = fdmCreateEl("div", "ct-omni-ctx-sep ct-menu-separator")
    omniTopSep.setAttribute(cstring"role", cstring"separator")
    menuEl.appendChild(omniTopSep)

    let opts = getOptions()
    let specs = buildOmniscienceContextMenuSpec(
      opts, globalOmniscienceRegistry,
      includeModeSelector = includeModeSelector,
      justSavedDefault = justSavedDefault)
    for sp in specs:
      case sp.kind
      of omaHeader:
        let hdr = fdmCreateEl("div", "ct-omni-ctx-header ct-menu-section-header")
        hdr.setAttribute(cstring"role", cstring"presentation")
        fdmText(hdr, sp.label)
        menuEl.appendChild(hdr)
      of omaSeparator:
        let sep = fdmCreateEl("div", "ct-omni-ctx-sep ct-menu-separator")
        sep.setAttribute(cstring"role", cstring"separator")
        menuEl.appendChild(sep)
      of omaSetDisplayMode, omaSetValueFilter, omaToggleLabelAlignment, omaSetAsDefault:
        let btn = fdmCreateEl("button",
          "ct-omni-ctx-item ct-menu-item" &
            (if sp.disabled: " is-disabled ct-menu-item--disabled" else: ""))
        btn.setAttribute(cstring"type", cstring"button")
        btn.setAttribute(cstring"role",
          cstring(if sp.isRadio: "menuitemradio" else: "menuitemcheckbox"))
        btn.setAttribute(cstring"aria-checked",
          cstring(if sp.checked: "true" else: "false"))
        btn.setAttribute(cstring"data-omni-action", cstring(fdmMenuActionKey(sp)))
        btn.setAttribute(cstring"data-omni-checked",
          cstring(if sp.checked: "true" else: "false"))
        if sp.disabled:
          btn.setAttribute(cstring"disabled", cstring"disabled")

        let left = fdmCreateEl("span", "ct-omni-ctx-left")
        let chk = fdmCreateEl("span",
          "ct-omni-ctx-check" & (if sp.checked: " is-checked" else: ""))
        if sp.checked:
          fdmText(chk, if sp.isRadio: "●" else: "✓")
        left.appendChild(chk)
        let lbl = fdmCreateEl("span", "ct-menu-item-label")
        fdmText(lbl, sp.label)
        left.appendChild(lbl)
        btn.appendChild(left)

        if sp.hint.len > 0:
          let hEl = fdmCreateEl("span", "ct-omni-ctx-hint ct-menu-item-sublabel")
          fdmText(hEl, sp.hint)
          btn.appendChild(hEl)

        if not sp.disabled:
          bindCtxMenuAction(btn, sp, handleAction)
        menuEl.appendChild(btn)

  proc openMenu(x, y: float; isLocal: bool) =
    justSavedDefault = false
    renderMenu()
    menuEl.removeAttribute(cstring"hidden")
    fdmPositionContextMenu(menuEl, surface, x, y, isLocal)

  let ctxHandle = fdmBindContextMenu(surface, proc(cx, cy: float) =
    openMenu(cx, cy, isLocal = false))
  let dismissHandle = fdmBindMenuDismiss(menuEl, closeMenu)

  result = (
    openAtLocal: proc(x, y: float) = openMenu(x, y, isLocal = true),
    dispose: proc() =
      fdmDisposeHandle(ctxHandle)
      fdmDisposeHandle(dismissHandle)
  )

proc scenarioSourceText(sc: FlowDisplayScenario): string =
  var lines: seq[string] = @[]
  for ln in sc.lines:
    lines.add(ln.text)
  lines.join("\n")

proc modeLabel(m: OmniscienceDisplayMode): string =
  case m
  of odmDefault: "Default"
  of odmInline: "Inline"
  of odmTimeline: "Timeline"

proc modeDataKey(m: OmniscienceDisplayMode): string =
  case m
  of odmDefault: "default"
  of odmInline: "inline"
  of odmTimeline: "timeline"

proc backendDataKey(b: EditorBackendKind): string =
  case b
  of ebkMonaco: "monaco"
  of ebkSharedEditor: "shared-editor"

proc filterLabel(f: FlowValueDisplayFilter): string =
  case f
  of fvdfBefore: "Before"
  of fvdfAfter: "After"
  of fvdfBeforeAndAfter: "Before => After"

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

proc bindVarFocusClick(el: dom.Node; loopId: int; varName: string;
                       onFocusVar: proc(id: int; name: string)) =
  fdmBindClick(el, proc() = onFocusVar(loopId, varName))

proc bindLoopIterClick(el: dom.Node; loopId, iter: int;
                       onPick: proc(id, it: int)) =
  fdmBindClick(el, proc() = onPick(loopId, iter))

proc fdmSyncLoopControlInPlace*(ctrlRoot, sliderNode: dom.Node;
                                iter, maxIt: int;
                                updateSlider: bool) =
  ## Update a mounted `renderFlowLoopControl` + `noUiSlider` IN PLACE with ZERO
  ## ViewZone tear-down and ZERO slider destruction/flickering!
  let itVal = iter
  let itStr = cstring($iter)
  let chW = cstring($(max(1, ($iter).len) + 1) & "ch")
  let canBack = iter > 0
  let canFwd = iter < maxIt
  {.emit: ["""
    (function(root, slider, itVal, itStr, chW, canBack, canFwd, updSlider) {
      if (root) {
        var ta = root.querySelector ? root.querySelector('.flow-loop-textarea') : null;
        if (ta) {
          if (ta.value !== itStr) ta.value = itStr;
          ta.style.width = chW;
        }
        var btns = root.querySelectorAll ? root.querySelectorAll('button, .flow-loop-button') : [];
        if (btns.length >= 2) {
          var b0 = btns[0], b1 = btns[btns.length - 1];
          b0.disabled = !canBack;
          if (b0.classList) b0.classList.toggle('disabled', !canBack);
          b0.setAttribute('aria-disabled', canBack ? 'false' : 'true');
          b1.disabled = !canFwd;
          if (b1.classList) b1.classList.toggle('disabled', !canFwd);
          b1.setAttribute('aria-disabled', canFwd ? 'false' : 'true');
        }
      }
      if (updSlider && slider && slider.noUiSlider) {
        try {
          var cur = Math.floor(Number(slider.noUiSlider.get()));
          if (cur !== itVal) slider.noUiSlider.set(itVal);
        } catch (e) {}
      }
    })(""", ctrlRoot, ", ", sliderNode, ", ", itVal, ", ", itStr, ", ", chW,
      ", ", canBack, ", ", canFwd, ", ", updateSlider, ");"].}

proc fdmUpdateTimelineRowInPlace(
    scrollBox, trackEl: dom.Element;
    trackScroll: float;
    activeIter: int;
    isStretched: bool;
    needleLeftPx: float) =
  ## Update one Zoomable Loop Timeline variable row IN PLACE on slider drag or
  ## iteration change (scroll transform, active column highlight, stretched
  ## sticky label, and condensed strip needle) with ZERO DOM tear-down!
  let scStr = cstring(fmt"{trackScroll:.1f}")
  let txStr = cstring(if trackScroll > 0.1: fmt"translateX(-{trackScroll:.1f}px)" else: "")
  let actStr = cstring($activeIter)
  let nLeft = cstring(fmt"{needleLeftPx:.1f}px")
  {.emit: ["""
    (function(sb, tr, sc, tx, scStr, actStr, isStretched, nLeft) {
      if (sb) {
        sb.setAttribute('data-scroll-left', scStr);
      }
      if (!tr) return;
      tr.style.transform = tx;
      var oldAct = tr.querySelectorAll('.is-active-iter');
      for (var i = 0; i < oldAct.length; i++) oldAct[i].classList.remove('is-active-iter');
      var nextAct = tr.querySelector('[data-iter-idx="' + actStr + '"]');
      if (nextAct) nextAct.classList.add('is-active-iter');
      if (isStretched) {
        var cells = tr.querySelectorAll('.ct-flow-loop-val-cell.is-stretched-cell');
        for (var j = 0; j < cells.length; j++) {
          var c = cells[j];
          var cx = Number(c.getAttribute('data-col-x') || '0');
          var cw = Number(c.getAttribute('data-col-w') || '0');
          var sp = c.querySelector('.ct-flow-loop-val-text');
          if (sp) {
            var shift = sc > cx ? Math.max(0, Math.min(sc - cx, Math.max(0, cw - 76))) : 0;
            sp.style.transform = shift > 0.5 ? ('translateX(' + shift.toFixed(1) + 'px)') : '';
          }
        }
      }
      var needle = tr.querySelector('.ct-flow-loop-active-marker');
      if (needle) needle.style.left = nLeft;
    })(""", scrollBox, ", ", trackEl, ", ", trackScroll, ", ", txStr, ", ", scStr,
      ", ", actStr, ", ", isStretched, ", ", nLeft, ");"].}

proc buildLoopControlNode(
    position, stepCount, loopId, activeIter, maxIt: int;
    getActive: proc(id: int): int;
    onPick: proc(id, it: int; fromSlider: bool)): dom.Node =
  ## Closure-safe wrapper around `renderFlowLoopControl` reading live `getActive`
  ## so repeated `<` / `>` clicks work cleanly IN PLACE without rebuilding DOM!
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
        onPick(loopId, getActive(loopId) - 1, false),
      onForward: proc(inp: FlowInput) =
        inp.prevent = true; inp.stop = true
        onPick(loopId, getActive(loopId) + 1, false),
      onCommit: proc(it: int; viaBlur: bool) =
        if not viaBlur or it != getActive(loopId):
          onPick(loopId, it, false)))
  result = cast[dom.Node](node)
  fdmStopMouseDown(result)

proc attachDeferredLoopSlider(
    sliderNode: dom.Node;
    loopId, maxIt, activeIter: int;
    onPick: proc(id, it: int; fromSlider: bool)) =
  ## Closure-safe `noUiSlider` mount so each loop's slider updates its OWN `loopId`!
  discard ensureFlowLoopSliderWhenLaidOut(sliderNode, maxIt, activeIter,
    proc(it: int) = onPick(loopId, it, true))

proc buildLoopZoomHoverDom(
    lpId: int;
    loopRelZoom: float;
    loopIsAtIdeal: bool;
    isEditing: bool;
    onApplyRelZoom: proc(targetLpId: int; desiredRel: float; snapIdeal: bool);
    onScrubStart: proc(targetLpId: int);
    onScrubMove: proc(targetLpId: int; nextZoom: float; snapped: bool);
    onScrubEnd: proc(targetLpId: int; nextZoom: float; snapped: bool);
    onStartEdit: proc(targetLpId: int);
    onCancelEdit: proc()): dom.Element =
  ## Closure-safe helper so Nim JS `for`-loop hoisting NEVER cross-wires `<`, `>`,
  ## click-to-type, or exponential scrubbing across multiple loop headers!
  let lid = lpId
  let startRel = loopRelZoom
  let pctStr = $(int(round(startRel * 100.0))) & "%"
  let zoomHover = fdmCreateEl("div",
    "ct-flow-loop-zoom-hover" &
    (if loopIsAtIdeal: " is-at-fit" else: ""))
  zoomHover.setAttribute(cstring"data-zoom-control", cstring($lid))
  zoomHover.setAttribute(cstring"data-loop-rel-pct", cstring(pctStr))
  fdmStopMouseDown(zoomHover)

  let zLeft = fdmCreateEl("button", "ct-flow-zoom-btn")
  zLeft.setAttribute(cstring"type", cstring"button")
  zLeft.setAttribute(cstring"title", cstring"Zoom out")
  zLeft.setAttribute(cstring"data-zoom-action", cstring"out")
  fdmText(zLeft, "‹")
  fdmBindClick(zLeft, proc() =
    let nxt = startRel / 1.25
    onApplyRelZoom(lid, nxt, abs(nxt - 1.0) <= 0.06))
  zoomHover.appendChild(zLeft)

  if isEditing:
    let zInput = fdmCreateEl("input", "ct-flow-zoom-input")
    zInput.setAttribute(cstring"type", cstring"text")
    zInput.setAttribute(cstring"value", cstring(pctStr))
    zInput.setAttribute(cstring"data-zoom-input", cstring"true")
    fdmBindZoomInput(zInput,
      onCommit = proc(rawVal: cstring) =
        let parsed = parseZoomInput($rawVal, 1.0)
        if parsed.ok:
          onApplyRelZoom(lid, parsed.zoom, abs(parsed.zoom - 1.0) <= 0.02)
        else:
          onCancelEdit(),
      onCancel = onCancelEdit)
    zoomHover.appendChild(zInput)
  else:
    let zScrub = fdmCreateEl("button",
      "ct-flow-zoom-scrub-val" & (if loopIsAtIdeal: " is-at-fit" else: ""))
    zScrub.setAttribute(cstring"type", cstring"button")
    zScrub.setAttribute(cstring"data-zoom-scrub", cstring"true")
    zScrub.setAttribute(cstring"title",
      cstring"Relative to this loop's ideal focus (100%). Drag to scrub or click to type.")
    fdmText(zScrub, pctStr)
    fdmBindZoomScrubber(zScrub,
      onScrubStart = proc() =
        onScrubStart(lid),
      onScrubMove = proc(dx: float) =
        let res = computeScrubZoom(startRel, dx, 1.0)
        fdmClearElement(zScrub)
        fdmText(zScrub, $(int(round(res.zoom * 100.0))) & "%")
        if res.snappedToFit: fdmAddClass(zScrub, cstring"is-at-fit")
        else: fdmRemoveClass(zScrub, cstring"is-at-fit")
        onScrubMove(lid, res.zoom, res.snappedToFit),
      onScrubEnd = proc(dx: float) =
        let res = computeScrubZoom(startRel, dx, 1.0)
        onScrubEnd(lid, res.zoom, res.snappedToFit),
      onClickEdit = proc() =
        onStartEdit(lid))
    zoomHover.appendChild(zScrub)

  let zRight = fdmCreateEl("button", "ct-flow-zoom-btn")
  zRight.setAttribute(cstring"type", cstring"button")
  zRight.setAttribute(cstring"title", cstring"Zoom in")
  zRight.setAttribute(cstring"data-zoom-action", cstring"in")
  fdmText(zRight, "›")
  fdmBindClick(zRight, proc() =
    let nxt = startRel * 1.25
    onApplyRelZoom(lid, nxt, abs(nxt - 1.0) <= 0.06))
  zoomHover.appendChild(zRight)

  zoomHover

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
    timelineZoomScale: float = 1.0;
    initialAlignment: OmniscienceLabelAlignment = olaAfterCode;
    initialContextMenuOpen: bool = false;
    folding: bool = true;
    customDispScenario: Option[FlowDisplayScenario] = none(FlowDisplayScenario);
    customTlScenario: Option[FlowTimelineScenario] = none(FlowTimelineScenario)): proc() =
  ## Mount production Omniscience directly inside EITHER Monaco (`ebkMonaco`)
  ## OR `SharedEditor` (`ebkSharedEditor`) using the exact same production
  ## components (`renderFlowVariableChip`, `renderFlowLoopControl`, `noUiSlider`).
  let scope = hooks.nextScope()
  let dispScenario =
    if customDispScenario.isSome: customDispScenario.get
    else: settlementDisplayScenario()
  let tlScenario =
    if customTlScenario.isSome: customTlScenario.get
    else:
      batchVerifierTimelineScenario(
        focusedLoopId = timelineFocusedLoopId,
        zoomScale = timelineZoomScale)
  let dispLoopLine =
    if dispScenario.loopHeaderLine > 0: dispScenario.loopHeaderLine
    elif dispScenario.path == FlowModesSettlementPath: 4
    else: 0
  let dispLoopBodyLine =
    if dispScenario.loopBodyFirstLine > 0: dispScenario.loopBodyFirstLine
    elif dispLoopLine > 0: dispLoopLine + 1
    else: dispScenario.stopLine
  let dispLoopMaxIter =
    if dispScenario.loopTotalIters > 0: dispScenario.loopTotalIters - 1
    elif dispScenario.path == FlowModesSettlementPath: 3
    else: 0

  # Per-editor local options snapshot (changes stay local to THIS editor unless
  # the user explicitly clicks "Set as Default" in the right-click menu).
  var localOpts = getDefaultOmniscienceOptions()
  localOpts.displayMode = initialMode
  localOpts.valueFilter = fvdfBeforeAndAfter
  localOpts.labelAlignment = initialAlignment
  var currentMode = localOpts.displayMode
  var currentFilter = localOpts.valueFilter
  var activeStopLine =
    if currentMode == odmTimeline: tlScenario.stopLine else: dispScenario.stopLine
  var focusedLoopId = timelineFocusedLoopId
  var focusedVarName = ""
  var zoomScale = clamp(timelineZoomScale, TimelineMinZoom, TimelineMaxZoom)
  # Independent focus, zoom, and horizontal scroll state per top-level loop tree!
  proc rootLoopIdFor(loopId: int): int =
    var cur = loopId
    var guard = 0
    while guard < tlScenario.loops.len:
      inc guard
      var parentId = -1
      for lp in tlScenario.loops:
        if lp.loopId == cur:
          parentId = lp.parentLoopId
          break
      if parentId < 0:
        return cur
      cur = parentId
    loopId

  var rootFocusByRoot = initTable[int, TimelineRootFocus]()
  var focusedVarByRoot = initTable[int, string]()
  var scrollLeftByRoot = initTable[int, float]()
  for lp in tlScenario.loops:
    if lp.parentLoopId < 0:
      rootFocusByRoot[lp.loopId] = TimelineRootFocus(
        rootLoopId: lp.loopId,
        focusedLoopId: lp.loopId,
        zoomScale: 1.0)
      scrollLeftByRoot[lp.loopId] = 0.0
  block:
    let initRoot = rootLoopIdFor(timelineFocusedLoopId)
    if rootFocusByRoot.hasKey(initRoot):
      rootFocusByRoot[initRoot] = TimelineRootFocus(
        rootLoopId: initRoot,
        focusedLoopId: timelineFocusedLoopId,
        zoomScale: zoomScale)

  proc buildRootFocusSeq(): seq[TimelineRootFocus] =
    for lp in tlScenario.loops:
      if lp.parentLoopId < 0:
        if rootFocusByRoot.hasKey(lp.loopId):
          result.add(rootFocusByRoot[lp.loopId])
        else:
          result.add(TimelineRootFocus(
            rootLoopId: lp.loopId, focusedLoopId: lp.loopId, zoomScale: 1.0))

  var editingZoomLoopId = -1
  var scrubbingZoomLoopId = -1
  var snappedToFitFeedback = false
  var initialTimelineScrollApplied = false
  var activeIterByLoop = initTable[int, int]()
  if timelineFocusedLoopId == 2:
    # Start right beside the b=0 -> b=1 outer-loop instance boundary (iter 15 | 16)
    # so the distinct outer-loop instance seam is immediately visible on screen!
    activeIterByLoop[1] = 0
    activeIterByLoop[2] = 15
    activeIterByLoop[3] = 12
  else:
    activeIterByLoop[1] = 1
    activeIterByLoop[2] = 18
    activeIterByLoop[3] = 12
  var defaultLoopIter = 2  # Active pass for `for i in 0..4` in Default mode (0..3)
  var defaultValueTracker = initFlowValueChangeTracker("story-default-" & $scope)
  var disposed = false

  # Demand-driven Core <-> ViewModel viewport & pixel-budget protocol instance!
  var viewportProto = initOmniscienceViewportProtocol()
  var backfillTimerId = 0

  proc alignDataKey(a: OmniscienceLabelAlignment): string =
    if a == olaAlignedColumn: "aligned-column" else: "after-code"

  let surface = fdmCreateEl("div", "ct-flow-editor-surface")
  surface.setAttribute(cstring"data-omniscience-mode", cstring(modeDataKey(currentMode)))
  surface.setAttribute(cstring"data-flow-display-mode", cstring(modeDataKey(currentMode)))
  surface.setAttribute(cstring"data-editor-backend", cstring(backendDataKey(backend)))
  surface.setAttribute(cstring"data-flow-filter", cstring(filterDataKey(currentFilter)))
  surface.setAttribute(cstring"data-label-alignment", cstring(alignDataKey(localOpts.labelAlignment)))
  discard isonim_dom.appendChild(isonim_dom.Node(container), cast[isonim_dom.Node](surface))

  var modeButtons: seq[tuple[mode: OmniscienceDisplayMode, el: dom.Element]] = @[]
  var filterButtons: seq[tuple[flt: FlowValueDisplayFilter, el: dom.Element]] = @[]
  var filterGroupEl: dom.Element = nil
  var repaintFn: proc() = nil

  proc updateSwitcherActiveState() =
    localOpts.displayMode = currentMode
    localOpts.valueFilter = currentFilter
    surface.setAttribute(cstring"data-omniscience-mode", cstring(modeDataKey(currentMode)))
    surface.setAttribute(cstring"data-flow-display-mode", cstring(modeDataKey(currentMode)))
    surface.setAttribute(cstring"data-flow-filter", cstring(filterDataKey(currentFilter)))
    surface.setAttribute(cstring"data-label-alignment", cstring(alignDataKey(localOpts.labelAlignment)))
    # D-134: tabs say `aria-selected`, not `aria-pressed` (a toggle's state).
    for entry in modeButtons:
      let on = entry.mode == currentMode
      if on: fdmAddClass(entry.el, cstring"active")
      else: fdmRemoveClass(entry.el, cstring"active")
      entry.el.setAttribute(cstring"aria-selected", cstring(ariaSelected(on)))
    for entry in filterButtons:
      let on = entry.flt == currentFilter
      if on: fdmAddClass(entry.el, cstring"active")
      else: fdmRemoveClass(entry.el, cstring"active")
      entry.el.setAttribute(cstring"aria-selected", cstring(ariaSelected(on)))
    if not filterGroupEl.isNil:
      fdmSetStyle(filterGroupEl, "display", "inline-flex")

  let ctxMenu = attachOmniscienceContextMenu(
    surface = surface,
    getOptions = proc(): OmniscienceEditorOptions = localOpts,
    setOptions = proc(nextOpts: OmniscienceEditorOptions) =
      localOpts = nextOpts
      currentMode = nextOpts.displayMode
      currentFilter = nextOpts.valueFilter
      updateSwitcherActiveState(),
    includeModeSelector = true,
    onChanged = proc() =
      if repaintFn != nil: repaintFn())

  if showModeTabs:
    let bar = fdmCreateEl("div", "ct-flow-editor-switcher")
    let modeGrp = fdmCreateEl("div", "ct-flow-switcher-group")
    # D-134: both groups are tab lists, named for screen readers;
    # keyboard_focus moves in them.
    modeGrp.setAttribute(cstring"role", cstring(TabListRole))
    modeGrp.setAttribute(cstring"aria-label", cstring"Display mode")
    proc onPickMode(targetMode: OmniscienceDisplayMode) =
      if currentMode != targetMode:
        currentMode = targetMode
        updateSwitcherActiveState()
        if repaintFn != nil: repaintFn()
    for m in [odmDefault, odmInline, odmTimeline]:
      let btn = fdmCreateEl("button", "ct-flow-switcher-btn")
      btn.setAttribute(cstring"type", cstring"button")
      btn.setAttribute(cstring"data-flow-mode-btn", cstring(modeDataKey(m)))
      btn.setAttribute(cstring"role", cstring(TabRole))
      fdmText(btn, modeLabel(m))
      bindModeChoice(btn, m, onPickMode)
      modeGrp.appendChild(btn)
      modeButtons.add((m, btn))
    bar.appendChild(modeGrp)

    filterGroupEl = fdmCreateEl("div", "ct-flow-switcher-group ct-flow-filter-group")
    filterGroupEl.setAttribute(cstring"role", cstring(TabListRole))
    filterGroupEl.setAttribute(cstring"aria-label", cstring"Values shown")
    proc onPickFilter(targetFilter: FlowValueDisplayFilter) =
      if currentFilter != targetFilter:
        currentFilter = targetFilter
        updateSwitcherActiveState()
        if repaintFn != nil: repaintFn()
    for f in [fvdfBefore, fvdfAfter, fvdfBeforeAndAfter]:
      let btn = fdmCreateEl("button", "ct-flow-switcher-btn")
      btn.setAttribute(cstring"type", cstring"button")
      btn.setAttribute(cstring"data-flow-filter-btn", cstring(filterDataKey(f)))
      btn.setAttribute(cstring"role", cstring(TabRole))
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
    if currentMode == odmTimeline: tlScenario.path else: dispScenario.path
  let initStopLine =
    if currentMode == odmTimeline: tlScenario.stopLine else: dispScenario.stopLine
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
  var scrollDisposable: JsObject = nil
  var hiddenAreasDisposable: JsObject = nil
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
      options: js{ isWholeLine: true, className: execCls,
                   marginClassName: cstring"ct-gutter-exec-row" }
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

  proc moveDebuggerCursorInPlace(nextLine: int; isLoopScenario: bool) =
    ## Move the debugger execution cursor (gutter arrow + active execution line
    ## highlight) IN PLACE to `nextLine` (the beginning of the selected loop
    ## iteration's block) without tearing down ViewZones or sliders!
    if nextLine <= 0:
      return
    activeStopLine = nextLine
    surface.setAttribute(cstring"data-debugger-line", cstring($nextLine))
    let sl = nextLine
    editor.udUpdateOptions(js{
      lineNumbers: (proc(line: int): cstring =
        editorGutterLineHtml(cstring($line), executionLine = line == sl))
    })
    applyBaseDecorations(nextLine, isLoopScenario)
    if not sharedEd.isNil:
      let stopOff = sharedEd.lineStartOffset(max(0, nextLine - 1))
      sharedEd.setSelectionOffsets(stopOff, stopOff)
      sharedEd.render()

  proc addZonesBatched(zones: seq[FlowZoneSpec]; hiddenLines: HashSet[int]) =
    var afterLines: seq[int] = @[]
    var heights: seq[int] = @[]
    var nodes: seq[dom.Node] = @[]
    for z in zones:
      let ownerLn = if z.ownerLine > 0: z.ownerLine else: z.afterLine
      if ownerLn > 0 and ownerLn in hiddenLines:
        continue
      afterLines.add(z.afterLine)
      heights.add(z.heightPx)
      nodes.add(z.domNode)
    viewZoneIds = fdmBatchReplaceViewZones(editor, viewZoneIds, afterLines, heights, nodes)

  # -------------------------------------------------------------------------
  # Mode 1: Default Shipped Omniscience (replaces orphaned `Panels/Flow`)
  #   - Production `.ct-omni-value` chips beside each executed line
  #   - Shipped `renderFlowLoopControl` + `noUiSlider` above `for i in 0..4`
  #   - Subtle value-change pulse (`ct-omni-value-changed`) on changed chips
  #     when stepping across loop iterations
  # -------------------------------------------------------------------------
  func settlementPassValues(lnNum: int; baseVals: seq[FlowExprValueInput];
                            iterP: int): seq[FlowExprValueInput] =
    ## Interactive pass values for the active display scenario's loop.
    if dispScenario.loopPassValues.len > 0:
      let p = clamp(iterP, 0, dispScenario.loopPassValues.high)
      return dispScenario.loopPassValues[p].getOrDefault(lnNum, baseVals)
    if dispScenario.path != FlowModesSettlementPath:
      return baseVals
    let passAmts = [180, 290, 250, 210]
    let passPrevSums = [0, 180, 470, 730]
    let passNextSums = [180, 470, 730, 950]
    let p = clamp(iterP, 0, 3)
    let pAmt = passAmts[p]
    let pDebit = pAmt + 10
    case lnNum
    of 4:
      @[FlowExprValueInput(
        name: "i", beforeText: $(max(0, p - 1)), afterText: $p,
        hasBefore: p > 0, hasAfter: true)]
    of 5:
      @[FlowExprValueInput(name: "amt", afterText: $pAmt, hasAfter: true),
        FlowExprValueInput(name: "i", beforeText: $p, hasBefore: true)]
    of 6:
      @[FlowExprValueInput(name: "debit", afterText: $pDebit, hasAfter: true),
        FlowExprValueInput(name: "amt", beforeText: $pAmt, hasBefore: true),
        FlowExprValueInput(name: "fee", beforeText: "10", hasBefore: true)]
    of 7:
      @[FlowExprValueInput(name: "debit", beforeText: $pDebit, hasBefore: true)]
    of 8:
      @[FlowExprValueInput(name: "sum", beforeText: $passPrevSums[p],
                           afterText: $passNextSums[p],
                           hasBefore: true, hasAfter: true),
        FlowExprValueInput(name: "debit", beforeText: $pDebit, hasBefore: true)]
    else:
      baseVals

  proc mountSettlementLoopSlider(
      sourceLines: seq[string]; hiddenLines: HashSet[int];
      initialIter: int; sliderIdSuffix: string;
      onIterChange: proc(nextIter: int; fromSlider: bool)): tuple[ctrlNode, sliderTrack: dom.Node] =
    ## Mount the shipped loop control + `noUiSlider` ViewZone directly above
    ## the scenario's loop line (`dispLoopLine`), shared by Default and Inline modes.
    if dispLoopLine <= 0 or dispLoopMaxIter <= 0 or dispLoopLine in hiddenLines:
      addZonesBatched(@[], hiddenLines)
      return (nil, nil)
    let afterLn = max(0, dispLoopLine - 1)
    let contentW = max(520.0, float(editor.udContentWidth()))
    let scrollbarW = float(max(12, fdmGetVerticalScrollbarWidth(editor)))
    let zoneEl = fdmCreateEl("div", "flow-view-zone ct-flow-loop-hdr-zone")
    appendIndentGuidesToZone(editor, zoneEl, afterLn, sourceLines, tabSize = 2)

    let ctrlWrap = fdmCreateEl("div", "ct-flow-loop-hdr-controls")
    let indentPx = fdmGetOffsetForColumn(editor, dispLoopLine, 3)
    fdmSetStyle(ctrlWrap, "left", fmt"{indentPx:.1f}px")

    let loopCtrl = renderFlowLoopControl[WebRenderer, isonim_dom.Element](
      WebRenderer(),
      FlowLoopControl(
        position: dispLoopLine,
        stepCount: (dispLoopMaxIter + 1) * 10,
        live: true,
        iteration: initialIter,
        allIterations: dispLoopMaxIter,
        canBack: initialIter > 0,
        canForward: initialIter < dispLoopMaxIter),
      @[],
      FlowLoopControlHandlers(
        onBack: proc(inp: FlowInput) =
          inp.prevent = true; inp.stop = true
          onIterChange(defaultLoopIter - 1, false),
        onForward: proc(inp: FlowInput) =
          inp.prevent = true; inp.stop = true
          onIterChange(defaultLoopIter + 1, false),
        onCommit: proc(it: int; viaBlur: bool) =
          onIterChange(it, false)))
    let ctrlNode = cast[dom.Node](loopCtrl)
    fdmStopMouseDown(ctrlNode)
    ctrlWrap.appendChild(ctrlNode)
    zoneEl.appendChild(ctrlWrap)

    var sliderTrack: dom.Node = nil
    if dispLoopMaxIter >= 2:
      let sliderHost = fdmCreateEl("div", "ct-flow-loop-hdr-slider-host is-inline-slider")
      let inlineSliderW = min(220.0, max(120.0, contentW - indentPx - scrollbarW - 260.0))
      fdmSetStyle(sliderHost, "width", fmt"{inlineSliderW:.1f}px")
      let sliderContainer = flowLoopSliderContainerDom(
        cstring(fmt"ct-omni-{sliderIdSuffix}-slider-{scope}"), "")
      sliderTrack = sliderContainer.firstChild
      sliderHost.appendChild(sliderContainer)
      fdmStopMouseDown(sliderHost)
      ctrlWrap.appendChild(sliderHost)

    addZonesBatched(@[FlowZoneSpec(afterLine: afterLn, ownerLine: dispLoopLine, isLoopHeader: true, heightPx: 30, domNode: zoneEl)], hiddenLines)
    if not sliderTrack.isNil:
      activeSliderNodes.add(sliderTrack)
      discard ensureFlowLoopSliderWhenLaidOut(sliderTrack, dispLoopMaxIter, initialIter, proc(it: int) =
        onIterChange(it, true))
    (ctrlNode, sliderTrack)

  proc renderDefaultMode() =
    let hiddenLines = fdmHiddenLines(editor)
    var sourceLines: seq[string] = @[]
    for ln in dispScenario.lines: sourceLines.add(ln.text)

    let p = clamp(defaultLoopIter, 0, dispLoopMaxIter)

    var annotatedLines: seq[int] = @[]
    for ln in dispScenario.lines:
      if ln.values.len > 0: annotatedLines.add(ln.line)
    let maxCodePx = float(editor.udMaxLineOffset(annotatedLines))
    let railLeftPx = int(ceil(maxCodePx)) + 16

    var liveRowByLine = initTable[int, dom.Element]()
    var ctrlNodeRef: dom.Node = nil
    var sliderTrackRef: dom.Node = nil

    proc fillDefaultLineRow(rowDiv: dom.Element; lnNum: int;
                            baseVals: seq[FlowExprValueInput]; iterP: int;
                            triggerPulse: bool) =
      fdmClearElement(rowDiv)
      let lineVals = settlementPassValues(lnNum, baseVals, iterP)

      let nowTs = fdmPerfNow()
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
          scope = scope, lineIdx = lnNum, chipIdx = idx,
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
        let elapsedMs = defaultValueTracker.observeChipValueElapsed(
          dispScenario.path, lnNum, v.name, rawVal, nowMs = nowTs)
        rowDiv.appendChild(chip)
        if triggerPulse and elapsedMs >= 0.0:
          fdmScheduleValueChangePulse(chip, cstring(FlowValueChangedClass), elapsedMs)

    proc updateDefaultIterInPlace(nextIter: int; fromSlider: bool) =
      let c = clamp(nextIter, 0, dispLoopMaxIter)
      if c == defaultLoopIter: return
      defaultLoopIter = c
      fdmSyncLoopControlInPlace(ctrlNodeRef, sliderTrackRef, c, dispLoopMaxIter,
                                updateSlider = not fromSlider)
      for ln in dispScenario.lines:
        if ln.line in liveRowByLine:
          fillDefaultLineRow(liveRowByLine[ln.line], ln.line, ln.values, c, triggerPulse = true)
      # Move debugger cursor to the beginning of the loop's block
      moveDebuggerCursorInPlace(dispLoopBodyLine, isLoopScenario = false)

    # Shipped loop slider header ViewZone directly above line 4 (`for i in 0..4 {`).
    let sliderRefs = mountSettlementLoopSlider(
      sourceLines, hiddenLines, p, "def", updateDefaultIterInPlace)
    ctrlNodeRef = sliderRefs.ctrlNode
    sliderTrackRef = sliderRefs.sliderTrack

    # Production `.ct-omni-value` chips beside every evaluated visible line.
    for ln in dispScenario.lines:
      if ln.values.len == 0 or ln.line in hiddenLines: continue
      let lineEndPx = int(ceil(fdmGetOffsetForColumn(editor, ln.line, ln.text.len + 1)))
      let rowLeftPx =
        if localOpts.labelAlignment == olaAlignedColumn: railLeftPx
        else: lineEndPx + 14

      let hostDiv = fdmCreateEl("div", "ct-omni-default-widget-host")
      let rowDiv = fdmCreateEl("div", "ct-omni-default-row")
      fdmSetStyle(rowDiv, "marginLeft", $rowLeftPx & "px")
      rowDiv.setAttribute(cstring"data-flow-line", cstring($ln.line))
      rowDiv.setAttribute(cstring"data-label-left-px", cstring($rowLeftPx))
      fillDefaultLineRow(rowDiv, ln.line, ln.values, p, triggerPulse = false)
      liveRowByLine[ln.line] = rowDiv

      hostDiv.appendChild(rowDiv)
      let wid = udContentWidget(cstring(fmt"ct-omni-def-{scope}-{ln.line}"),
                                hostDiv, ln.line)
      editor.udAddContentWidget(wid)
      contentWidgets.add(wid)

  # -------------------------------------------------------------------------
  # Mode 2: Inline Token-Level `after` `injectedText` Inlays
  #         (Styled identically to shipped `.ct-omni-value`, with interactive
  #          loop slider above `for` loops just like Default & Timeline modes!)
  # -------------------------------------------------------------------------
  proc renderInlineMode() =
    let hiddenLines = fdmHiddenLines(editor)
    var sourceLines: seq[string] = @[]
    for ln in dispScenario.lines: sourceLines.add(ln.text)
    let p = clamp(defaultLoopIter, 0, dispLoopMaxIter)

    var ctrlNodeRef: dom.Node = nil
    var sliderTrackRef: dom.Node = nil

    proc applyInlineInlays(iterP: int) =
      truncatedInlayMap.clear()
      var decs: seq[JsObject] = @[]
      for ln in dispScenario.lines:
        if ln.values.len == 0 or ln.line in hiddenLines:
          continue
        let lineVals = settlementPassValues(ln.line, ln.values, iterP)
        let inlays = computeInlineInlayPlacements(
          ln.text, lineVals, filter = currentFilter,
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
          # Plain text in Monaco's markdown hover (`markdownText`): the name
          # and the value are the recording's.
          let hoverVal = cstring(markdownText(inlay.name & " = " & inlay.fullText))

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

    proc updateInlineIterInPlace(nextIter: int; fromSlider: bool) =
      let c = clamp(nextIter, 0, dispLoopMaxIter)
      if c == defaultLoopIter: return
      defaultLoopIter = c
      fdmSyncLoopControlInPlace(ctrlNodeRef, sliderTrackRef, c, dispLoopMaxIter,
                                updateSlider = not fromSlider)
      applyInlineInlays(c)
      moveDebuggerCursorInPlace(dispLoopBodyLine, isLoopScenario = false)

    let sliderRefs = mountSettlementLoopSlider(
      sourceLines, hiddenLines, p, "inline", updateInlineIterInPlace)
    ctrlNodeRef = sliderRefs.ctrlNode
    sliderTrackRef = sliderRefs.sliderTrack

    applyInlineInlays(p)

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
    let hiddenLines = fdmHiddenLines(editor)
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

    # Reserve clean room past code AND past shipped loop control + hover zoom %
    # so `< iteration [N] from M > [< 100% >]` NEVER touches the right-side slider!
    let minHeaderLeftPx = 376.0
    let tableStartPx = int(ceil(max(maxCodePx + 14.0, minHeaderLeftPx)))
    let scrollbarW = float(max(12, fdmGetVerticalScrollbarWidth(editor)))
    let tableViewportPx = max(220.0, contentW - float(tableStartPx) - scrollbarW - 10.0)
    let rootFocuses = buildRootFocusSeq()

    let plan = computeMultilineLoopTableLayout(
      tlScenario.sourceLines,
      tlScenario.loops,
      focusedLoopId = focusedLoopId,
      zoomScale = zoomScale,
      editorContentWidthPx = float(tableStartPx) + tableViewportPx + 16.0,
      charWidthPx = cw,
      railGapPx = 12.0,
      minLegiblePx = 76.0,
      minShrinkPx = 14.0,
      rootFocuses = rootFocuses)

    let timeline = computeZoomableLoopTimeline(
      tlScenario.loops,
      focusedLoopId = focusedLoopId,
      zoomScale = zoomScale,
      viewportWidthPx = tableViewportPx,
      minLegiblePx = 76.0,
      minShrinkPx = 14.0,
      rootFocuses = rootFocuses)

    let focusedFitZoom = computeFitZoomScale(
      tlScenario.loops,
      focusedLoopId = focusedLoopId,
      viewportWidthPx = tableViewportPx,
      minLegiblePx = 76.0,
      minShrinkPx = 14.0)

    proc rootMaxScroll(rootId: int): float =
      var maxW = 0.0
      for tr in timeline.tracks:
        if tr.rootLoopId == rootId and tr.totalWidthPx > maxW:
          maxW = tr.totalWidthPx
      max(0.0, maxW - tableViewportPx)

    proc scrollLeftForRoot(rootId: int): float =
      let raw = scrollLeftByRoot.getOrDefault(rootId, 0.0)
      clamp(raw, 0.0, rootMaxScroll(rootId))

    if not initialTimelineScrollApplied:
      initialTimelineScrollApplied = true
      for tr in timeline.tracks:
        if tr.focused and tr.totalWidthPx > tableViewportPx + 2.0:
          let initAct = clamp(activeIterByLoop.getOrDefault(tr.loopId, 0),
                              0, max(0, tr.iterationCount - 1))
          scrollLeftByRoot[tr.rootLoopId] = computeScrollLeftForIteration(
            tr, initAct, tableViewportPx, 0.0, tr.totalWidthPx)
    for lp in tlScenario.loops:
      if lp.parentLoopId < 0:
        scrollLeftByRoot[lp.loopId] = scrollLeftForRoot(lp.loopId)

    let primaryScroll = scrollLeftForRoot(rootLoopIdFor(focusedLoopId))

    # Demand-driven Core <-> ViewModel viewport & pixel-budget negotiation!
    var syncedPlan = plan
    syncedPlan.timeline = timeline
    viewportProto.syncViewport(
      syncedPlan,
      firstVisibleLine = 1,
      lastVisibleLine = tlScenario.sourceLines.len,
      scrollLeftPx = primaryScroll,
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

    var liveLoopHeaders = initTable[int, tuple[
      zoneEl: dom.Element,
      ctrlNode: dom.Node,
      sliderNode: dom.Node,
      maxIt: int,
      iterCount: int
    ]]()
    var liveTimelineRows: seq[tuple[
      loopId: int,
      scrollBox: dom.Element,
      trackEl: dom.Element,
      tr: TimelineLoopTrack
    ]] = @[]

    proc getLiveActiveIter(loopId: int): int =
      for lp in tlScenario.loops:
        if lp.loopId == loopId:
          return activeIterFor(loopId, lp.iterationCount)
      0

    proc setActiveIter(loopId, iter: int; fromSlider: bool = false) =
      var targetCount = 1
      var targetParent = -1
      var targetFirstBodyLine = activeStopLine
      for lp in tlScenario.loops:
        if lp.loopId == loopId:
          targetCount = max(1, lp.iterationCount)
          targetParent = lp.parentLoopId
          targetFirstBodyLine = min(lp.lastLine, lp.firstLine + 1)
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
      # Scroll the newly chosen iteration's column cleanly into view within THIS
      # top-level loop tree ONLY, and update every mounted loop control, slider,
      # row transform, active highlight, and condensed needle IN PLACE — zero
      # ViewZone teardown, zero slider flicker, and zero cross-talk to sibling
      # top-level loops!
      let tr = findTrack(loopId)
      let treeRootId = tr.rootLoopId
      let curTreeScroll = scrollLeftForRoot(treeRootId)
      let nextTreeScroll = computeScrollLeftForIteration(
        tr, clamped, tableViewportPx, curTreeScroll, tr.totalWidthPx)
      scrollLeftByRoot[treeRootId] = nextTreeScroll
      for hdrLpId, hdr in liveLoopHeaders:
        let curIt = activeIterFor(hdrLpId, hdr.iterCount)
        hdr.zoneEl.setAttribute(cstring"data-active-iter", cstring($curIt))
        let shouldMoveSlider = (not fromSlider) or (hdrLpId != loopId)
        fdmSyncLoopControlInPlace(hdr.ctrlNode, hdr.sliderNode, curIt, hdr.maxIt, shouldMoveSlider)
      for row in liveTimelineRows:
        if row.tr.rootLoopId != treeRootId:
          continue
        let curIt = activeIterFor(row.loopId, row.tr.iterationCount)
        let rowOverflows = row.tr.totalWidthPx > tableViewportPx + 2.0
        let rowScroll =
          if rowOverflows:
            clamp(nextTreeScroll, 0.0, max(0.0, row.tr.totalWidthPx - tableViewportPx))
          else: 0.0
        var needleLeft = 0.0
        if curIt >= 0 and curIt < row.tr.columns.len:
          let ac = row.tr.columns[curIt]
          needleLeft = ac.xPx + ac.widthPx * 0.5
        fdmUpdateTimelineRowInPlace(
          row.scrollBox, row.trackEl, rowScroll, curIt, row.tr.stretched, needleLeft)
      # Move debugger cursor to the beginning of this loop iteration's block IN PLACE!
      moveDebuggerCursorInPlace(targetFirstBodyLine, isLoopScenario = true)

    proc setActiveIterClick(loopId, iter: int) =
      setActiveIter(loopId, iter, fromSlider = false)

    proc collectLoopDemands(targetLoopId: int): seq[LoopVarWidthDemand] =
      var valsByVar = initTable[string, seq[string]]()
      var varOrder: seq[string] = @[]
      for lp in tlScenario.loops:
        if lp.loopId != targetLoopId: continue
        for iterVals in lp.perIterationValues:
          for v in iterVals:
            if not hasRecordedValue(v): continue
            if v.name notin valsByVar:
              valsByVar[v.name] = @[]
              varOrder.add v.name
            let s =
              if v.beforeText.len > 0 and v.afterText.len > 0 and v.beforeText != v.afterText:
                v.beforeText & " => " & v.afterText
              elif v.value.len > 0: v.value
              elif v.afterText.len > 0: v.afterText
              else: v.beforeText
            valsByVar[v.name].add s
      for nm in varOrder:
        result.add measureLoopVarDemand(nm, valsByVar[nm], charWidthPx = cw * 0.88)

    proc focusLoopOrVar(targetLoopId: int; targetVar: string) =
      ## Negotiate the optimal column width for `targetLoopId` inside its OWN
      ## top-level loop tree — independent of any sibling top-level loops!
      let treeRoot = rootLoopIdFor(targetLoopId)
      let prevFocus = rootFocusByRoot.getOrDefault(
        treeRoot, TimelineRootFocus(rootLoopId: treeRoot, focusedLoopId: treeRoot, zoomScale: 1.0))
      let prevVar = focusedVarByRoot.getOrDefault(treeRoot, "")
      let nextVar =
        if targetVar.len > 0 and prevFocus.focusedLoopId == targetLoopId and prevVar == targetVar:
          ""  # Clicking an already-focused variable returns to loop-level balanced focus
        else:
          targetVar
      focusedLoopId = targetLoopId
      focusedVarName = nextVar
      focusedVarByRoot[treeRoot] = nextVar
      editingZoomLoopId = -1
      scrubbingZoomLoopId = -1
      snappedToFitFeedback = true

      # Measure the track's natural zoom=1.0 column width so negotiated px maps cleanly to zoomScale.
      var iterCount = 1
      for lp in tlScenario.loops:
        if lp.loopId == targetLoopId:
          iterCount = max(1, lp.iterationCount)
          break
      let baseColW = computeLoopIdealColumnWidth(iterCount, tableViewportPx, 76.0, 14.0)

      var nextTreeZoom = 1.0
      let demands = collectLoopDemands(targetLoopId)
      if nextVar.len > 0 and demands.len > 0:
        let neg = negotiateLoopFocusWidth(
          demands,
          focusedVar = nextVar,
          availableTableWidthPx = tableViewportPx,
          totalIterations = iterCount,
          baseColWidthPx = baseColW,
          minVisibleCols = 3,
          minValuesTierPx = 76.0)
        nextTreeZoom = clamp(neg.zoomScale, TimelineMinZoom, TimelineMaxZoom)
      zoomScale = nextTreeZoom
      rootFocusByRoot[treeRoot] = TimelineRootFocus(
        rootLoopId: treeRoot,
        focusedLoopId: targetLoopId,
        zoomScale: nextTreeZoom)

      # Scroll active iteration of the newly focused loop cleanly into view in THIS root tree!
      let nextTimeline = computeZoomableLoopTimeline(
        tlScenario.loops, focusedLoopId = targetLoopId, zoomScale = nextTreeZoom,
        viewportWidthPx = tableViewportPx, minLegiblePx = 76.0, minShrinkPx = 14.0,
        rootFocuses = buildRootFocusSeq())
      for tr in nextTimeline.tracks:
        if tr.loopId == targetLoopId:
          let act = activeIterFor(targetLoopId, tr.iterationCount)
          scrollLeftByRoot[treeRoot] = computeScrollLeftForIteration(
            tr, act, tableViewportPx, 0.0, tr.totalWidthPx)
          break
      if repaintFn != nil: repaintFn()

    proc fitLoop(targetLoopId: int) =
      focusLoopOrVar(targetLoopId, "")

    proc applyLoopWheelZoom(targetLpId: int; deltaY: float) =
      let factor =
        if deltaY < 0.0: 1.16
        elif deltaY > 0.0: 1.0 / 1.16
        else: 1.0
      if factor == 1.0: return
      let treeRoot = rootLoopIdFor(targetLpId)
      let curFocus = rootFocusByRoot.getOrDefault(
        treeRoot, TimelineRootFocus(rootLoopId: treeRoot, focusedLoopId: treeRoot, zoomScale: 1.0))
      editingZoomLoopId = -1
      let raw = clamp(curFocus.zoomScale * factor, TimelineMinZoom, TimelineMaxZoom)
      let snapped = abs(ln(raw)) <= 0.06
      let nextZ = if snapped: 1.0 else: raw
      focusedLoopId = curFocus.focusedLoopId
      zoomScale = nextZ
      snappedToFitFeedback = snapped
      rootFocusByRoot[treeRoot] = TimelineRootFocus(
        rootLoopId: treeRoot, focusedLoopId: curFocus.focusedLoopId, zoomScale: nextZ)
      if repaintFn != nil: repaintFn()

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
      let treeScroll = scrollLeftForRoot(tr.rootLoopId)
      let trackScroll =
        if trackOverflows:
          clamp(treeScroll, 0.0, max(0.0, tr.totalWidthPx - tableViewportPx))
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
        for colIdx, col in tr.columns:
          let iterIdx = col.iteration
          let isActiveCol = iterIdx == activeIter
          let isInstanceStart = tr.parentLoopId >= 0 and colIdx > 0 and
                                col.parentIteration != tr.columns[colIdx - 1].parentIteration
          let v =
            if iterIdx < perIterValues.len: perIterValues[iterIdx]
            else: TimelineIterValue(name: varName)
          let cellActive = hasRecordedValue(v)
          let (txt, isDelta) = if cellActive: formatIterCellText(v) else: ("", false)
          let cellSkipped = not cellActive
          let cellEl = fdmCreateEl("div",
            "ct-flow-loop-val-cell" &
            (if cellActive and (v.changed or isDelta): " is-changed" else: "") &
            (if isActiveCol: " is-active-iter" else: "") &
            (if isInstanceStart: " is-instance-start" else: "") &
            (if tr.stretched: " is-stretched-cell" else: "") &
            (if cellSkipped: " is-not-taken" else: ""))
          fdmSetStyle(cellEl, "width", fmt"{col.widthPx:.2f}px")
          cellEl.setAttribute(cstring"data-iter-idx", cstring($iterIdx))
          cellEl.setAttribute(cstring"data-cell-active", cstring(if cellActive: "true" else: "false"))
          if tr.stretched:
            cellEl.setAttribute(cstring"data-col-x", cstring(fmt"{col.xPx:.1f}"))
            cellEl.setAttribute(cstring"data-col-w", cstring(fmt"{col.widthPx:.1f}"))
          if isInstanceStart:
            cellEl.setAttribute(cstring"data-instance-start", cstring"true")
          let valSpan = fdmCreateEl("span", "ct-flow-loop-val-text")
          # Keep stretched enclosing outer-loop values pinned inside the
          # visible viewport while scrolling inner iterations!
          if tr.stretched and trackScroll > col.xPx:
            let stickyShift = clamp(trackScroll - col.xPx, 0.0, max(0.0, col.widthPx - 76.0))
            if stickyShift > 0.5:
              fdmSetStyle(valSpan, "transform", fmt"translateX({stickyShift:.1f}px)")
          if cellActive:
            let fullRawText =
              if isDelta and v.beforeText.len > 0 and v.afterText.len > 0:
                v.beforeText & " => " & v.afterText
              else: txt
            let adapted = formatAdaptiveLoopCellValue(fullRawText, col.widthPx, cw * 0.86)
            if isDelta and v.beforeText.len > 0 and v.afterText.len > 0 and adapted == fullRawText:
              let bEl = fdmCreateEl("span", "ct-flow-val-before")
              fdmText(bEl, v.beforeText)
              let arEl = fdmCreateEl("span", "ct-flow-val-arrow")
              fdmText(arEl, "=>")
              let aEl = fdmCreateEl("span", "ct-flow-val-after")
              fdmText(aEl, v.afterText)
              valSpan.appendChild(bEl)
              valSpan.appendChild(arEl)
              valSpan.appendChild(aEl)
            else:
              fdmText(valSpan, adapted)
            if adapted != fullRawText:
              cellEl.setAttribute(cstring"title", cstring(varName & " = " & fullRawText))
          else:
            cellEl.setAttribute(cstring"title", cstring(varName & ": not executed on iteration " & $iterIdx))
          cellEl.appendChild(valSpan)
          bindLoopIterClick(cellEl, lpId, iterIdx, setActiveIterClick)
          trackEl.appendChild(cellEl)
      of ttShrinked:
        for colIdx, col in tr.columns:
          let iterIdx = col.iteration
          let isActiveCol = iterIdx == activeIter
          let isInstanceStart = tr.parentLoopId >= 0 and colIdx > 0 and
                                col.parentIteration != tr.columns[colIdx - 1].parentIteration
          let v =
            if iterIdx < perIterValues.len: perIterValues[iterIdx]
            else: TimelineIterValue(name: varName)
          let cellActive = hasRecordedValue(v)
          let tickCell = fdmCreateEl("div",
            "ct-flow-loop-shrink-cell" &
            (if isActiveCol: " is-active-iter" else: "") &
            (if isInstanceStart: " is-instance-start" else: "") &
            (if not cellActive: " is-not-taken" else: ""))
          fdmSetStyle(tickCell, "width", fmt"{col.widthPx:.2f}px")
          tickCell.setAttribute(cstring"data-iter-idx", cstring($iterIdx))
          tickCell.setAttribute(cstring"data-cell-active", cstring(if cellActive: "true" else: "false"))
          if isInstanceStart:
            tickCell.setAttribute(cstring"data-instance-start", cstring"true")
          bindLoopIterClick(tickCell, lpId, iterIdx, setActiveIterClick)
          trackEl.appendChild(tickCell)
      of ttContinuous:
        let budget = findBudget(lpId)
        let strip = fdmCreateEl("div", "ct-flow-loop-cont-strip")
        fdmSetStyle(strip, "width", fmt"{tr.totalWidthPx:.1f}px")
        fdmSetStyle(strip, "backgroundImage",
          variableActivityStripGradient(perIterValues, tr.iterationCount, tr.totalWidthPx, isLight))
        var activeCount = 0
        for iterIdx in 0 ..< tr.iterationCount:
          if iterIdx < perIterValues.len and hasRecordedValue(perIterValues[iterIdx]):
            inc activeCount
        strip.setAttribute(cstring"data-pixel-buckets", cstring($max(16, budget.pixelBucketCount)))
        strip.setAttribute(cstring"data-active-cells", cstring($activeCount))
        strip.setAttribute(cstring"data-total-cells", cstring($tr.iterationCount))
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
      let wheelLpId = lpId
      fdmBindZoomWheel(scrollBox, proc(dy: float) = applyLoopWheelZoom(wheelLpId, dy))
      liveTimelineRows.add((lpId, scrollBox, trackEl, tr))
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

    # 1. Shipped Loop Header ViewZone directly above each visible `for` line (`firstLine - 1`):
    #    - Left:  Shipped `renderFlowLoopControl` (`< iteration [N] from M >`)
    #             + Hover-only zoom percentage control (`< 100% >`, scoped to THIS top-level loop tree!)
    #    - Right: Shipped `noUiSlider` spanning the columns
    for lp in tlScenario.loops:
      if lp.firstLine in hiddenLines:
        continue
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

      # Closure-safe production `renderFlowLoopControl` (reads live active iter for in-place updates)!
      let loopCtrlNode = buildLoopControlNode(
        lp.firstLine, lpId * 100 + lp.firstLine, lpId, activeIter, maxIt,
        getLiveActiveIter, setActiveIter)
      ctrlWrap.appendChild(loopCtrlNode)
      zoneEl.appendChild(ctrlWrap)

      # Compute THIS loop's own zoom percentage relative to its OWN ideal focus
      # width (`100%` when this loop is ideally focused, `<100%` when condensed,
      # `>100%` when stretched around an inner loop!).
      let idealColW = max(1.0, tr.idealColumnWidthPx)
      let curColW =
        if tr.iterationCount > 0: tr.totalWidthPx / float(tr.iterationCount)
        else: idealColW
      let loopRelZoom = max(0.01, curColW / idealColW)
      let loopIsAtIdeal = abs(loopRelZoom - 1.0) <= 0.025

      proc applyLoopRelativeZoom(targetLpId: int; desiredRel: float; snapIdeal: bool) =
        let targetRoot = rootLoopIdFor(targetLpId)
        editingZoomLoopId = -1
        focusedLoopId = targetLpId
        focusedVarName = ""
        focusedVarByRoot[targetRoot] = ""
        let clampedRel = clamp(desiredRel, TimelineMinZoom, TimelineMaxZoom)
        let nextTreeZoom = if snapIdeal: 1.0 else: clampedRel
        zoomScale = nextTreeZoom
        snappedToFitFeedback = snapIdeal
        rootFocusByRoot[targetRoot] = TimelineRootFocus(
          rootLoopId: targetRoot,
          focusedLoopId: targetLpId,
          zoomScale: nextTreeZoom)
        let nextTl = computeZoomableLoopTimeline(
          tlScenario.loops, focusedLoopId = targetLpId, zoomScale = nextTreeZoom,
          viewportWidthPx = tableViewportPx, minLegiblePx = 76.0, minShrinkPx = 14.0,
          rootFocuses = buildRootFocusSeq())
        for ntr in nextTl.tracks:
          if ntr.loopId == targetLpId:
            let act = activeIterFor(targetLpId, ntr.iterationCount)
            scrollLeftByRoot[targetRoot] = computeScrollLeftForIteration(
              ntr, act, tableViewportPx, 0.0, ntr.totalWidthPx)
            break
        if repaintFn != nil: repaintFn()

      # Right-aligned hover-only zoom percentage spanning ONLY the whitespace
      # between the loop counter and `tableStartPx - 8px` (never triggered when
      # hovering over the slider itself!), flush with the variable labels below.
      let tableActions = fdmCreateEl("div", "ct-flow-loop-hdr-table-actions")
      let actionsRightPx = float(tableStartPx) - 8.0
      let actionsLeftPx = min(actionsRightPx - 72.0, max(indentPx + 204.0, actionsRightPx - 148.0))
      let actionsWidthPx = max(72.0, actionsRightPx - actionsLeftPx)
      fdmSetStyle(tableActions, "left", fmt"{actionsLeftPx:.1f}px")
      fdmSetStyle(tableActions, "width", fmt"{actionsWidthPx:.1f}px")

      let zoomHover = buildLoopZoomHoverDom(
        lpId = lpId,
        loopRelZoom = loopRelZoom,
        loopIsAtIdeal = loopIsAtIdeal,
        isEditing = (editingZoomLoopId == lpId),
        onApplyRelZoom = applyLoopRelativeZoom,
        onScrubStart = proc(targetId: int) =
          scrubbingZoomLoopId = targetId,
        onScrubMove = proc(targetId: int; nextZ: float; snapped: bool) =
          let targetRoot = rootLoopIdFor(targetId)
          focusedLoopId = targetId
          focusedVarName = ""
          focusedVarByRoot[targetRoot] = ""
          let nextTreeZoom = clamp(nextZ, TimelineMinZoom, TimelineMaxZoom)
          zoomScale = nextTreeZoom
          snappedToFitFeedback = snapped
          rootFocusByRoot[targetRoot] = TimelineRootFocus(
            rootLoopId: targetRoot,
            focusedLoopId: targetId,
            zoomScale: nextTreeZoom)
          if repaintFn != nil: repaintFn(),
        onScrubEnd = proc(targetId: int; nextZ: float; snapped: bool) =
          scrubbingZoomLoopId = -1
          applyLoopRelativeZoom(targetId, nextZ, snapped),
        onStartEdit = proc(targetId: int) =
          editingZoomLoopId = targetId
          if repaintFn != nil: repaintFn(),
        onCancelEdit = proc() =
          editingZoomLoopId = -1
          if repaintFn != nil: repaintFn())

      tableActions.appendChild(zoomHover)
      zoneEl.appendChild(tableActions)

      # Right side (`tableStartPx`, flush with column grid edges!):
      # Shipped `noUiSlider` spanning the loop's exact rendered column width!
      let sliderHost = fdmCreateEl("div", "ct-flow-loop-hdr-slider-host")
      let sliderW = min(tr.totalWidthPx, tableViewportPx)
      fdmSetStyle(sliderHost, "left", $tableStartPx & "px")
      fdmSetStyle(sliderHost, "width", fmt"{max(96.0, sliderW):.1f}px")
      let sliderContainer = flowLoopSliderContainerDom(
        cstring(fmt"ct-omni-loop-slider-{scope}-{lpId}"), "")
      let sliderTrackNode = sliderContainer.firstChild
      sliderHost.appendChild(sliderContainer)
      fdmStopMouseDown(sliderHost)
      zoneEl.appendChild(sliderHost)
      liveLoopHeaders[lpId] = (zoneEl, loopCtrlNode, sliderTrackNode, maxIt, lp.iterationCount)
      deferredSliders.add((sliderTrackNode, lpId, maxIt, activeIter))

      zones.add(FlowZoneSpec(
        afterLine: max(0, lp.firstLine - 1),
        ownerLine: lp.firstLine,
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
      let ln = lineLayout.line
      if ln in hiddenLines:
        continue
      let tr = findTrack(lineLayout.loopId)
      let lpId = lineLayout.loopId
      let activeIter = activeIterFor(lpId, tr.iterationCount)

      if lineLayout.rows.len == 1:
        let row = lineLayout.rows[0]
        let varName = row.name
        let srcText =
          if ln >= 1 and ln <= tlScenario.sourceLines.len: tlScenario.sourceLines[ln - 1]
          else: ""
        let lineEndPx = fdmGetOffsetForColumn(editor, ln, srcText.len + 1)
        let chipEstW = estimateLabelPillWidth(varName, cw)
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
            let leaderEnd = labelRightPx - chipEstW - ConnectorLabelGapPx
            if leaderEnd - leaderStart > 4.0:
              let leader = fdmCreateEl("span", "ct-flow-loop-inline-leader")
              leader.setAttribute(cstring"data-leader-start", cstring(fmt"{leaderStart:.3f}"))
              fdmSetStyle(leader, "left", fmt"{leaderStart:.1f}px")
              fdmSetStyle(leader, "width", fmt"{leaderEnd - leaderStart:.1f}px")
              inlineRow.appendChild(leader)

          let lblWrap = fdmCreateEl("div", "ct-flow-loop-label-wrap")
          fdmSetStyle(lblWrap, "left", fmt"{labelRightPx:.1f}px")
          let isVarFocused = (tr.focused and focusedVarByRoot.getOrDefault(tr.rootLoopId, "") == varName)
          let chip = fdmCreateEl("button",
            "ct-omni-value ct-flow-loop-init-cell is-var-focus-btn" &
            (if isVarFocused: " is-var-focused" else: ""))
          chip.setAttribute(cstring"type", cstring"button")
          chip.setAttribute(cstring"data-focus-var", cstring(varName))
          chip.setAttribute(cstring"data-focus-var-loop", cstring($lpId))
          chip.setAttribute(cstring"aria-pressed", cstring(if isVarFocused: "true" else: "false"))
          chip.setAttribute(cstring"title",
            cstring("Click to focus column width on '" & varName & "'"))
          let nameEl = fdmCreateEl("span", "ct-flow-loop-init-name")
          fdmText(nameEl, varName)
          chip.appendChild(nameEl)
          fdmStopMouseDown(chip)
          bindVarFocusClick(chip, lpId, varName, focusLoopOrVar)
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
          let chipEstW = estimateLabelPillWidth(varName, cw)

          # Identical SVG T-cap + wider-spaced dimmer dashed L-connector
          # starting right from the middle of the first letter (`varX + cw * 0.5`)!
          if row.foundInSource:
            let varX = fdmGetOffsetForColumn(editor, ln, row.targetCol + 1)
            let stemX = varX + cw * 0.5
            let rowCenterY = float(topPx) + float(LoopBoxH) * 0.5
            let elbowEnd = labelRightPx - chipEstW - ConnectorLabelGapPx
            zoneEl.appendChild(buildElbowTConnectorSvg(
              stemX, elbowEnd, 2.0, rowCenterY, varName, row.rowIndex))

          let lblWrap = fdmCreateEl("div", "ct-flow-loop-label-wrap")
          fdmSetStyle(lblWrap, "left", fmt"{labelRightPx:.1f}px")
          lblWrap.setAttribute(cstring"data-flow-var", cstring(varName))
          lblWrap.setAttribute(cstring"data-flow-row-index", cstring($row.rowIndex))

          let isVarFocused = (tr.focused and focusedVarByRoot.getOrDefault(tr.rootLoopId, "") == varName)
          let initChip = fdmCreateEl("button",
            "ct-omni-value ct-flow-loop-init-cell is-var-focus-btn" &
            (if isVarFocused: " is-var-focused" else: ""))
          initChip.setAttribute(cstring"type", cstring"button")
          initChip.setAttribute(cstring"data-focus-var", cstring(varName))
          initChip.setAttribute(cstring"data-focus-var-loop", cstring($lpId))
          initChip.setAttribute(cstring"aria-pressed", cstring(if isVarFocused: "true" else: "false"))
          initChip.setAttribute(cstring"title",
            cstring("Click to focus column width on '" & varName & "'"))
          let initName = fdmCreateEl("span", "ct-flow-loop-init-name")
          fdmText(initName, varName)
          initChip.appendChild(initName)
          fdmStopMouseDown(initChip)
          bindVarFocusClick(initChip, lpId, varName, focusLoopOrVar)
          lblWrap.appendChild(initChip)
          subEl.appendChild(lblWrap)

          let scrollBox = buildIterationTrackDom(
            tr, lpId, ln, varName, row.perIterationValues, activeIter, tableOverflows)
          subEl.appendChild(scrollBox)
          zoneEl.appendChild(subEl)

        zones.add(FlowZoneSpec(
          afterLine: ln,
          ownerLine: ln,
          isLoopHeader: false,
          heightPx: zoneH,
          domNode: zoneEl))

    # 3. Non-loop evaluated lines (variables outside loops):
    #    Use the EXACT SAME aligned-label + down-right elbow / leader treatment
    #    as loop variables so the entire Timeline view shares ONE vertical label
    #    rail (`tableStartPx - 8px`) and ONE vertical value rail (`tableStartPx`)!
    #    - Single-variable lines with enough gap before `tableStartPx` render
    #      inline on the same code line with horizontal leader + aligned label +
    #      value chip starting at `tableStartPx`.
    #    - Multi-variable lines (or single-variable lines whose code extends near
    #      `tableStartPx`) open a ViewZone with 1 sub-line per variable
    #      (rightmost-on-top -> leftmost-on-bottom), down-right hairline + dot
    #      elbow connectors into aligned labels at `tableStartPx - 8px`, unbroken
    #      indent guides, and value chips aligned at `tableStartPx`!
    const NonLoopTopPad = 6
    const NonLoopBoxH = 22
    const NonLoopRowGap = 4
    const NonLoopStride = NonLoopBoxH + NonLoopRowGap
    const NonLoopBottomPad = 6
    let nonLoopMaxChars = clamp(
      int(floor((tableViewportPx - 28.0) / max(6.0, cw * 0.86))),
      24, FlowMultilineMaxValueChars)
    let nonLoopMaxWidthCss = fmt"{int(max(120.0, tableViewportPx))}px"

    proc buildNonLoopLabelPill(varName: string): dom.Element =
      let chip = fdmCreateEl("span", "ct-omni-value ct-flow-loop-init-cell ct-flow-nonloop-label")
      chip.setAttribute(cstring"data-nonloop-label", cstring(varName))
      let nameEl = fdmCreateEl("span", "ct-flow-loop-init-name")
      fdmText(nameEl, varName)
      chip.appendChild(nameEl)
      chip

    proc buildNonLoopValueWrap(lnNum, chipIdx: int; ann: FlowMultilineAnnotation): dom.Element =
      let valWrap = fdmCreateEl("div", "ct-flow-nonloop-val-wrap")
      fdmSetStyle(valWrap, "position", "absolute")
      fdmSetStyle(valWrap, "top", "0")
      fdmSetStyle(valWrap, "bottom", "0")
      fdmSetStyle(valWrap, "left", $tableStartPx & "px")
      fdmSetStyle(valWrap, "maxWidth", nonLoopMaxWidthCss)
      fdmSetStyle(valWrap, "display", "flex")
      fdmSetStyle(valWrap, "alignItems", "center")
      fdmSetStyle(valWrap, "pointerEvents", "auto")
      valWrap.setAttribute(cstring"data-flow-line", cstring($lnNum))
      valWrap.setAttribute(cstring"data-flow-nonloop", cstring"true")
      valWrap.setAttribute(cstring"data-flow-var", cstring(ann.name))
      let chip = buildProductionValueChip(
        scope = scope, lineIdx = lnNum, chipIdx = chipIdx,
        name = ann.name,
        displayText = ann.value,
        beforeText = ann.beforeText,
        afterText = ann.afterText,
        mode = ann.mode,
        changed = ann.changed,
        truncated = ann.truncated,
        fullValue = ann.fullValue,
        tooltip = (if ann.truncated: ann.name & " = " & ann.fullValue else: ""),
        includeName = false,
        maxWidthCss = nonLoopMaxWidthCss,
        onShowFull = showPopover)
      fdmAddClass(chip, cstring"ct-flow-nonloop-val-chip")
      valWrap.appendChild(chip)
      valWrap

    for ln in tlScenario.nonLoopLines:
      if ln.values.len == 0 or ln.line in hiddenLines:
        continue
      let anns = computeMultilineAnnotations(
        ln.text, ln.values, charWidthPx = cw, filter = currentFilter,
        maxValueChars = nonLoopMaxChars, includeName = false)
      if anns.len == 0:
        continue

      let labelRightPx = float(tableStartPx) - 8.0
      let lineEndPx = fdmGetOffsetForColumn(editor, ln.line, ln.text.len + 1)
      let firstVarEstW = estimateLabelPillWidth(anns[0].name, cw)
      let availGap = float(tableStartPx) - lineEndPx
      let canRenderInline = (anns.len == 1) and (availGap >= firstVarEstW + 16.0)

      if canRenderInline:
        let ann = anns[0]
        let showLeader = availGap >= firstVarEstW + 28.0
        let hostDiv = fdmCreateEl("div", "ct-flow-loop-inline-widget-host")
        let inlineRow = fdmCreateEl("div", "ct-flow-loop-inline-row ct-flow-nonloop-inline-row")
        fdmSetStyle(inlineRow, "width", fmt"{float(tableStartPx) + tableViewportPx:.1f}px")
        inlineRow.setAttribute(cstring"data-flow-line", cstring($ln.line))
        inlineRow.setAttribute(cstring"data-flow-nonloop", cstring"true")
        inlineRow.setAttribute(cstring"data-flow-var", cstring(ann.name))
        inlineRow.setAttribute(cstring"data-inline-single-var", cstring"true")

        if showLeader:
          let leaderStart = lineEndPx + 10.0
          let leaderEnd = labelRightPx - firstVarEstW - ConnectorLabelGapPx
          if leaderEnd - leaderStart > 4.0:
            let leader = fdmCreateEl("span", "ct-flow-loop-inline-leader")
            leader.setAttribute(cstring"data-leader-start", cstring(fmt"{leaderStart:.3f}"))
            fdmSetStyle(leader, "left", fmt"{leaderStart:.1f}px")
            fdmSetStyle(leader, "width", fmt"{leaderEnd - leaderStart:.1f}px")
            inlineRow.appendChild(leader)

        let lblWrap = fdmCreateEl("div", "ct-flow-loop-label-wrap")
        fdmSetStyle(lblWrap, "left", fmt"{labelRightPx:.1f}px")
        lblWrap.appendChild(buildNonLoopLabelPill(ann.name))
        inlineRow.appendChild(lblWrap)

        inlineRow.appendChild(buildNonLoopValueWrap(ln.line, 0, ann))
        hostDiv.appendChild(inlineRow)

        let wid = udContentWidget(cstring(fmt"ct-flow-nonloop-inline-{scope}-{ln.line}"),
                                  hostDiv, ln.line)
        editor.udAddContentWidget(wid)
        contentWidgets.add(wid)
      else:
        let zoneH = NonLoopTopPad + anns.len * NonLoopStride - NonLoopRowGap + NonLoopBottomPad
        let zoneEl = fdmCreateEl("div", "flow-view-zone ct-flow-ml-zone ct-flow-loop-var-zone ct-flow-nonloop-ml-zone")
        zoneEl.setAttribute(cstring"data-flow-line", cstring($ln.line))
        zoneEl.setAttribute(cstring"data-flow-nonloop", cstring"true")
        zoneEl.setAttribute(cstring"data-flow-var-count", cstring($anns.len))

        appendIndentGuidesToZone(editor, zoneEl, ln.line, tlScenario.sourceLines, tabSize = 2)

        for idx, ann in anns:
          let topPx = NonLoopTopPad + ann.rowIndex * NonLoopStride
          let subEl = fdmCreateEl("div", "ct-flow-ml-subline ct-flow-loop-var-subline")
          subEl.setAttribute(cstring"data-flow-line", cstring($ln.line))
          subEl.setAttribute(cstring"data-flow-nonloop", cstring"true")
          subEl.setAttribute(cstring"data-flow-var", cstring(ann.name))
          subEl.setAttribute(cstring"data-flow-row-index", cstring($ann.rowIndex))
          subEl.setAttribute(cstring"data-flow-target-col", cstring($ann.targetCol))
          fdmSetStyle(subEl, "top", $topPx & "px")
          fdmSetStyle(subEl, "height", $NonLoopBoxH & "px")

          let chipEstW = estimateLabelPillWidth(ann.name, cw)

          if ann.foundInSource:
            let varX = fdmGetOffsetForColumn(editor, ln.line, ann.targetCol + 1)
            let stemX = varX + cw * 0.5
            let rowCenterY = float(topPx) + float(NonLoopBoxH) * 0.5
            let elbowEnd = labelRightPx - chipEstW - ConnectorLabelGapPx
            zoneEl.appendChild(buildElbowTConnectorSvg(
              stemX, elbowEnd, 2.0, rowCenterY, ann.name, ann.rowIndex))

          let lblWrap = fdmCreateEl("div", "ct-flow-loop-label-wrap")
          fdmSetStyle(lblWrap, "left", fmt"{labelRightPx:.1f}px")
          lblWrap.setAttribute(cstring"data-flow-var", cstring(ann.name))
          lblWrap.setAttribute(cstring"data-flow-row-index", cstring($ann.rowIndex))
          lblWrap.appendChild(buildNonLoopLabelPill(ann.name))
          subEl.appendChild(lblWrap)

          subEl.appendChild(buildNonLoopValueWrap(ln.line, idx, ann))
          zoneEl.appendChild(subEl)

        zones.add(FlowZoneSpec(
          afterLine: ln.line,
          ownerLine: ln.line,
          isLoopHeader: false,
          heightPx: zoneH,
          domNode: zoneEl))

    zones.sort(proc(a, b: FlowZoneSpec): int =
      let c = cmp(a.afterLine, b.afterLine)
      if c != 0: c else: cmp(ord(a.isLoopHeader), ord(b.isLoopHeader)))

    addZonesBatched(zones, hiddenLines)

    # Mount real `noUiSlider` on each loop header (closure-safe!) after zones are in DOM.
    for entry in deferredSliders:
      activeSliderNodes.add(entry.node)
      attachDeferredLoopSlider(entry.node, entry.loopId, entry.maxIter, entry.activeIter, setActiveIter)

    # Snap every inline leader & elbow connector endpoint to the exact rendered
    # left edge of its variable label pill (`ConnectorLabelGapPx`), both now and
    # on the next paint frame (for Monaco's async ViewZone layout).
    fdmSyncConnectorEndpoints(surface, ConnectorLabelGapPx)
    fdmRequestAnimFrame(proc() =
      if not disposed:
        fdmSyncConnectorEndpoints(surface, ConnectorLabelGapPx))

  # -------------------------------------------------------------------------
  # Master Repaint (Re-entrancy guarded: removing a ViewZone containing a
  # focused iteration `<textarea>` synchronously fires `blur` -> `onCommit`;
  # guarding re-entrancy prevents duplicate ViewZones from ever being added!)
  # -------------------------------------------------------------------------
  var repaintInProgress = false
  var repaintQueued = false

  proc repaint() =
    if disposed or editor.isNil: return
    if repaintInProgress:
      repaintQueued = true
      return
    repaintInProgress = true
    try:
      while true:
        repaintQueued = false
        let isLoop = currentMode == odmTimeline
        let wantSource =
          if isLoop: tlScenario.sourceLines.join("\n")
          else: scenarioSourceText(dispScenario)
        let wantStopLine =
          if isLoop: tlScenario.stopLine else: dispScenario.stopLine

        clearOverlays()
        if wantSource != lastPaintedSource:
          editor.udSetValue(cstring(wantSource))
          lastPaintedSource = wantSource
          activeStopLine = wantStopLine
        let sl = activeStopLine
        surface.setAttribute(cstring"data-debugger-line", cstring($sl))
        editor.udUpdateOptions(js{
          lineNumbers: (proc(line: int): cstring =
            editorGutterLineHtml(cstring($line), executionLine = line == sl))
        })

        applyBaseDecorations(activeStopLine, isLoop)

        case currentMode
        of odmDefault: renderDefaultMode()
        of odmInline: renderInlineMode()
        of odmTimeline: renderLoopTimelineMode()

        if not sharedEd.isNil:
          sharedEd.render()

        if not repaintQueued or disposed:
          break
    finally:
      repaintInProgress = false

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
      if currentMode == odmTimeline: tlScenario.sourceLines.join("\n")
      else: scenarioSourceText(dispScenario)
    lastPaintedSource = initSource
    let stopLn = initStopLine
    var effectiveFolding = folding
    {.emit: ["""
      (function () {
        if (typeof document !== 'undefined' && document.documentElement) {
          var f = document.documentElement.getAttribute('data-ct-folding');
          if (f === 'off') """, effectiveFolding, """ = false;
          else if (f === 'on') """, effectiveFolding, """ = true;
        }
      })();
    """].}
    let foldCtrl = cstring(if effectiveFolding: "always" else: "never")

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
        folding: effectiveFolding,
        showFoldingControls: foldCtrl,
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
        folding: effectiveFolding,
        showFoldingControls: foldCtrl,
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
      installMonacoGutterSeparator(cast[JsObject](editor))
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

    scrollDisposable = fdmOnDidScrollChange(editor, proc() =
      if disposed or editor.isNil or currentMode != odmTimeline: return
      fdmSyncConnectorEndpoints(surface, ConnectorLabelGapPx))

    hiddenAreasDisposable = fdmOnDidChangeHiddenAreas(editor, proc() =
      if disposed or editor.isNil: return
      repaint())

    themeDisposable = fdmObserveTheme(proc() =
      if disposed or editor.isNil: return
      let nextTheme = monacoThemeFor(hooks.storyAppTheme())
      if not sharedEd.isNil:
        sharedEd.setDarkTheme(not fdmIsLightTheme())
      else:
        hooks.setMonacoTheme(cstring(nextTheme))
      if currentMode == odmTimeline:
        repaint())

    discard fdmSetTimeout(proc() =
      if disposed: return
      repaint()
      if stopLn > 15 and not editor.isNil:
        {.emit: "try { if (`editor`.revealLineInCenter) `editor`.revealLineInCenter(`stopLn`); } catch (_) {}".}
      if initialContextMenuOpen:
        ctxMenu.openAtLocal(310.0, 96.0)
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
    ctxMenu.dispose()
    fdmDisposeHandle(layoutDisposable)
    fdmDisposeHandle(scrollDisposable)
    fdmDisposeHandle(hiddenAreasDisposable)
    fdmDisposeHandle(themeDisposable)
    clearOverlays()
    if not editor.isNil: fdmDisposeEditor(editor)
    if not model.isNil: udDisposeModel(model)
    editorVm.dispose()
    container.innerHTML = ""
