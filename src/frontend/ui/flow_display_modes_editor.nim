## Real Monaco In-Editor renderer for all four Omniscience / Flow display modes
## and the Focus-Driven Zoomable Loop-Iteration Table.
##
## Every mode renders DIRECTLY INSIDE THE REAL PRODUCTION MONACO EDITOR
## (`monaco.editor.create`, real syntax highlighting, real line-number gutter,
## real `ViewZone`s, `ContentWidget`s, and `after` `injectedText` decorations):
##
##   1. `fdmParallel`     — Right-rail aligned columns (`ContentWidget`s) +
##                          column-header legend `ViewZone`.
##   2. `fdmMultiline`    — Between-lines `ViewZone`s: ONE variable per separate
##                          sub-line, initial cell placed directly beneath its
##                          exact identifier column in the source line above.
##   3. `fdmInline`       — Token-level inline inlays (`after` `injectedText`)
##                          right beside each identifier, with Before→After
##                          deltas and 30ch truncation + clickable popover.
##   4. `fdmLoopTimeline` — In-editor variation of `fdmMultiline`: each loop
##                          variable renders on its own sub-line with its
##                          initial cell directly below the variable, followed
##                          by a shared right-aligned single-column-per-iteration
##                          zoomable table (`ttValues` <-> `ttShrinked` <->
##                          `ttContinuous`) with live click-to-focus, smooth
##                          zoom, synchronized horizontal scroll, and exact
##                          pixel-hover inspection tooltips.

when not defined(js):
  {.error: "flow_display_modes_editor.nim requires the JS backend".}

import std/[algorithm, dom, jsffi, math, strformat, strutils, tables]
import isonim/viewmodel
import isonim/web/dom_api as isonim_dom

import ../lib/[monaco_appearance, monaco_lib]
import ../stories/flow_display_modes_stories
import ../view_vocabulary/editor_replay_classes
import ../viewmodel/store/replay_data_store
from ../viewmodel/viewmodels/diff_document import editorLanguageForPath
import ../viewmodel/viewmodels/[editor_gutter_lanes, editor_vm, flow_layout]
import ../viewmodel/views/isonim_editor_view
import ./review_diff_editor

type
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
# Monaco JS FFI helpers
# ---------------------------------------------------------------------------

proc fdmCreateEditor(host: isonim_dom.Element; options: JsObject): MonacoEditor
  {.importjs: "monaco.editor.create(#, #)".}

proc fdmDisposeEditor(editor: MonacoEditor)
  {.importjs: "(function(e){ if (e && typeof e.dispose === 'function') e.dispose(); })(#)".}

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

proc fdmBindClickWithRect(el: dom.Node; cb: proc(x, y: float)) {.importjs: """
  (function(el, cb) {
    if (!el) return;
    el.addEventListener('mousedown', function(e) {
      e.preventDefault();
      e.stopPropagation();
    });
    el.addEventListener('click', function(e) {
      e.preventDefault();
      e.stopPropagation();
      var r = el.getBoundingClientRect();
      cb(r.left, r.bottom + 6);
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

proc fdmBindSyncScroll(
    surfaceRoot: dom.Node;
    scrollEl: dom.Element;
    onScroll: proc(scrollLeft: float);
    onZoomWheel: proc(deltaY: float)) {.importjs: """
  (function(root, el, onScroll, onZoomWheel) {
    if (!el) return;
    el.addEventListener('scroll', function() {
      if (root && root.__ctSyncingFlowScroll) return;
      var sl = el.scrollLeft;
      if (root) {
        root.__ctSyncingFlowScroll = true;
        var all = root.querySelectorAll('.ct-flow-loop-table-scroll');
        for (var i = 0; i < all.length; i++) {
          if (all[i] !== el) all[i].scrollLeft = sl;
        }
        root.__ctSyncingFlowScroll = false;
      }
      onScroll(sl);
    }, { passive: true });
    el.addEventListener('wheel', function(e) {
      if (e.ctrlKey || e.metaKey || e.altKey) {
        e.preventDefault();
        e.stopPropagation();
        onZoomWheel(e.deltaY);
      } else if (e.shiftKey && Math.abs(e.deltaY) > 0) {
        e.preventDefault();
        el.scrollLeft += e.deltaY;
      }
    }, { passive: false });
  })(#, #, #, #)
""".}

proc fdmBindLoopSlider(
    trackEl: dom.Element;
    iterCount: int;
    onPick: proc(iter: int)) {.importjs: """
  (function(el, count, onPick) {
    if (!el || count <= 1) return;
    function pickFromClientX(cx) {
      var r = el.getBoundingClientRect();
      if (r.width <= 1) return;
      var ratio = Math.max(0, Math.min(1, (cx - r.left) / r.width));
      var idx = Math.round(ratio * (count - 1));
      onPick(idx);
    }
    el.addEventListener('mousedown', function(e) {
      e.preventDefault();
      e.stopPropagation();
      pickFromClientX(e.clientX);
      function onMove(ev) {
        ev.preventDefault();
        pickFromClientX(ev.clientX);
      }
      function onUp() {
        window.removeEventListener('mousemove', onMove);
        window.removeEventListener('mouseup', onUp);
      }
      window.addEventListener('mousemove', onMove);
      window.addEventListener('mouseup', onUp);
    });
  })(#, #, #)
""".}

proc fdmBindZoomScrubber(
    el: dom.Element;
    onScrubMove: proc(dx: float);
    onScrubEnd: proc(dx: float);
    onClickEdit: proc()) {.importjs: """
  (function(el, onMoveCb, onEndCb, onClickEdit) {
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
  })(#, #, #, #)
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

proc fdmSetScrollLeft(el: dom.Element; sl: float) {.importjs: "(function(e, s){ if (e) e.scrollLeft = s; })(#, #)".}

proc fdmApplyScrollLeftAll(surfaceRoot: dom.Node; scrollLeft: float) {.importjs: """
  (function(root, sl) {
    if (!root) return;
    root.__ctSyncingFlowScroll = true;
    var all = root.querySelectorAll('.ct-flow-loop-table-scroll');
    for (var i = 0; i < all.length; i++) {
      all[i].scrollLeft = sl;
    }
    root.__ctSyncingFlowScroll = false;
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

proc fdmSetInnerHtml(el: dom.Node; html: cstring) {.importjs: "(function(el, h){ if (el) el.innerHTML = h; })(#, #)".}

const EyeIconSvg = """<svg class="ct-flow-eye-svg" width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M2 12s3.5-6 10-6 10 6 10 6-3.5 6-10 6-10-6-10-6z"/><circle cx="12" cy="12" r="3"/></svg>"""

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

proc fdmGetContentLeft(editor: MonacoEditor): int {.importjs: """
  (function(e) {
    var info = e && typeof e.getLayoutInfo === 'function' ? e.getLayoutInfo() : null;
    return info ? (info.contentLeft | 0) : 0;
  })(#)
""".}

proc fdmGetVerticalScrollbarWidth(editor: MonacoEditor): int {.importjs: """
  (function(e) {
    var info = e && typeof e.getLayoutInfo === 'function' ? e.getLayoutInfo() : null;
    return info ? (info.verticalScrollbarWidth | 0) : 14;
  })(#)
""".}

# ---------------------------------------------------------------------------
# Color & gradient helpers for compressed loop strips (theme-aware)
# ---------------------------------------------------------------------------

proc continuousStripGradient(track: TimelineLoopTrack;
                             varValues: seq[TimelineIterValue];
                             isLight: bool): string =
  ## Build a single razor-sharp CSS linear-gradient representing every
  ## iteration of a compressed `ttContinuous` loop track (1 DOM node per sub-line).
  if track.columns.len == 0:
    return "transparent"
  let n = track.columns.len
  var stops: seq[string] = @[]
  for i, col in track.columns:
    let p0 = (float(i) * 100.0) / float(n)
    let p1 = (float(i + 1) * 100.0) / float(n)
    let varChanged =
      if i < varValues.len: varValues[i].changed
      else: col.changed
    let color =
      if isLight:
        case col.branchState
        of tbsWarning:
          if varChanged: "rgba(217, 119, 6, 0.78)" else: "rgba(217, 119, 6, 0.56)"
        of tbsNotTaken:
          "rgba(100, 116, 139, 0.24)"
        of tbsTaken:
          if varChanged: "rgba(37, 99, 235, 0.68)"
          elif (i mod 2) == 0: "rgba(13, 148, 136, 0.52)"
          else: "rgba(13, 148, 136, 0.36)"
        of tbsNeutral:
          if (i mod 2) == 0: "rgba(71, 85, 105, 0.36)" else: "rgba(71, 85, 105, 0.24)"
      else:
        case col.branchState
        of tbsWarning:
          if varChanged: "rgba(245, 158, 11, 0.78)" else: "rgba(245, 158, 11, 0.55)"
        of tbsNotTaken:
          "rgba(148, 163, 184, 0.20)"
        of tbsTaken:
          if varChanged: "rgba(96, 165, 250, 0.72)"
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

proc iterHeaderLabel(loopId, iter, parentIter: int): string =
  case loopId
  of 1: "Batch " & $iter
  of 2:
    let b = if parentIter >= 0: parentIter else: iter div 16
    let idx = iter mod 16
    "b" & $b & "·i" & $idx
  else:
    "s" & $iter

proc buildValueChipDom(name, displayText, beforeText, afterText: string;
                       mode: FlowValueMode;
                       changed, truncated: bool;
                       fullValue, tooltip: string;
                       includeName: bool;
                       onShowFull: proc(meta: TruncatedValueMeta; x, y: float)): dom.Element =
  ## Build a native CodeTracer `.ct-omni-value` chip element.
  let extra =
    (if changed: " ct-flow-chip-changed" else: "") &
    (if truncated: " ct-flow-chip-truncated" else: "")
  result = fdmCreateEl("div", "ct-omni-value ct-flow-ed-chip" & extra)
  if tooltip.len > 0:
    result.setAttribute(cstring"title", cstring(tooltip))

  if includeName and name.len > 0:
    let nameEl = fdmCreateEl("span", "flow-parallel-value-name ct-flow-ed-chip-name")
    fdmText(nameEl, name)
    result.appendChild(nameEl)

  let valWrap = fdmCreateEl("span", "flow-parallel-value-box ct-flow-ed-chip-val")
  case mode
  of fvmBeforeAndAfter:
    let bSpan = fdmCreateEl("span", "ct-flow-val-before")
    fdmText(bSpan, beforeText)
    let arrow = fdmCreateEl("span", "ct-flow-val-arrow")
    fdmText(arrow, "→")
    let aSpan = fdmCreateEl("span", "ct-flow-val-after")
    fdmText(aSpan, afterText)
    valWrap.appendChild(bSpan)
    valWrap.appendChild(arrow)
    valWrap.appendChild(aSpan)
  of fvmAfter:
    let arrow = fdmCreateEl("span", "ct-flow-val-arrow")
    fdmText(arrow, "→")
    let aSpan = fdmCreateEl("span", "ct-flow-val-after")
    fdmText(aSpan, if afterText.len > 0: afterText else: displayText.strip(chars = {'\xe2', '\x86', '\x92'}))
    valWrap.appendChild(arrow)
    valWrap.appendChild(aSpan)
  of fvmBefore:
    fdmText(valWrap, displayText)
  result.appendChild(valWrap)

  if truncated:
    let eyeBtn = fdmCreateEl("button", "ct-flow-eye-btn")
    eyeBtn.setAttribute(cstring"type", cstring"button")
    eyeBtn.setAttribute(cstring"title", cstring"Show full value")
    eyeBtn.setAttribute(cstring"aria-label", cstring("Show full value for " & name))
    fdmSetInnerHtml(eyeBtn, cstring(EyeIconSvg))
    let meta = TruncatedValueMeta(name: name, fullValue: fullValue, tooltip: tooltip)
    let cb = onShowFull
    fdmBindClickWithRect(eyeBtn, proc(x, y: float) =
      cb(meta, x, y))
    result.appendChild(eyeBtn)

proc scenarioSourceText(sc: FlowDisplayScenario): string =
  var lines: seq[string] = @[]
  for ln in sc.lines:
    lines.add(ln.text)
  lines.join("\n")

proc modeLabel(m: FlowDisplayMode): string =
  case m
  of fdmParallel: "Parallel"
  of fdmMultiline: "Multiline"
  of fdmInline: "Inline"
  of fdmLoopTimeline: "Loop Table"

proc modeDataKey(m: FlowDisplayMode): string =
  case m
  of fdmParallel: "parallel"
  of fdmMultiline: "multiline"
  of fdmInline: "inline"
  of fdmLoopTimeline: "timeline"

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

# Closure-safe event binders: Nim's JS backend hoists `let` inside `for` loops
# into function-scoped `var`, so loop-bound callbacks MUST be constructed inside
# a dedicated proc call to capture each iteration's value cleanly.
proc bindModeChoice(el: dom.Node; mode: FlowDisplayMode;
                    onPick: proc(m: FlowDisplayMode)) =
  fdmBindClick(el, proc() = onPick(mode))

proc bindFilterChoice(el: dom.Node; flt: FlowValueDisplayFilter;
                      onPick: proc(f: FlowValueDisplayFilter)) =
  fdmBindClick(el, proc() = onPick(flt))

proc bindLoopFocusClick(el: dom.Node; loopId: int; onFocus: proc(id: int)) =
  fdmBindClick(el, proc() = onFocus(loopId))

proc bindLoopIterClick(el: dom.Node; loopId, iter: int;
                       onPick: proc(id, it: int)) =
  fdmBindClick(el, proc() = onPick(loopId, iter))

proc bindLoopStepClick(el: dom.Node; loopId, delta: int;
                       onStep: proc(id, d: int)) =
  fdmBindClick(el, proc() = onStep(loopId, delta))

proc bindLoopSliderEvents(el: dom.Element; loopId, count: int;
                          onPick: proc(id, it: int)) =
  fdmBindLoopSlider(el, count, proc(it: int) = onPick(loopId, it))

proc bindLoopTrackEvents(
    trackEl: dom.Element;
    specs: seq[TimelineLoopSpec];
    timeline: ZoomableLoopTimelineLayout;
    loopId: int;
    varName: string;
    clickFocuses: bool;
    onHover: proc(hit: LoopVarHoverResult; cx, cy: float);
    onLeave: proc();
    onFocus: proc(id: int)) =
  fdmBindHoverAndFocus(
    trackEl,
    onMove = proc(localX, cx, cy: float) =
      let hit = resolveLoopVarHover(specs, timeline, loopId, varName, localX)
      onHover(hit, cx, cy),
    onLeave = onLeave,
    onClick = proc() =
      if clickFocuses:
        onFocus(loopId))

# ---------------------------------------------------------------------------
# Main Public Mount Proc (Real Monaco Editor!)
# ---------------------------------------------------------------------------

proc mountFlowDisplayModesInMonaco*(
    container: isonim_dom.Element;
    store: ReplayDataStore;
    hooks: FlowMonacoHooks;
    initialMode: FlowDisplayMode;
    showModeTabs: bool = false;
    timelineFocusedLoopId: int = 1;
    timelineZoomScale: float = 1.0): proc() =
  ## Mount a REAL CodeTracer Monaco editor (`monaco.editor.create`) rendering
  ## the requested Omniscience / Flow display mode directly inside the editor.
  let scope = hooks.nextScope()
  let dispScenario = settlementDisplayScenario()
  let tlScenario = batchVerifierTimelineScenario(
    focusedLoopId = timelineFocusedLoopId,
    zoomScale = timelineZoomScale)

  var currentMode = initialMode
  var currentFilter = fvdfBeforeAndAfter
  var focusedLoopId = timelineFocusedLoopId
  var zoomScale = clamp(timelineZoomScale, TimelineMinZoom, TimelineMaxZoom)
  var editingZoom = false
  var snappedToFitFeedback = false
  var tableScrollLeft = 0.0
  var activeIterByLoop = initTable[int, int]()
  # Default current iterations so the active column highlight is immediately
  # visible above the fold in both Outer Focused (`Batch 1`) and Inner Focused (`b0·i2`).
  if timelineFocusedLoopId == 2:
    activeIterByLoop[1] = 0
    activeIterByLoop[2] = 2
    activeIterByLoop[3] = 12
  else:
    activeIterByLoop[1] = 1
    activeIterByLoop[2] = 18
    activeIterByLoop[3] = 12
  var disposed = false

  # Outer editor surface (real Monaco sits directly inside).
  let surface = fdmCreateEl("div", "ct-flow-editor-surface")
  surface.setAttribute(cstring"data-flow-display-mode", cstring(modeDataKey(currentMode)))
  surface.setAttribute(cstring"data-flow-filter", cstring(filterDataKey(currentFilter)))
  discard isonim_dom.appendChild(isonim_dom.Node(container), cast[isonim_dom.Node](surface))

  # Optional minimal unobtrusive header switcher ONLY for the interactive story.
  var modeButtons: seq[tuple[mode: FlowDisplayMode, el: dom.Element]] = @[]
  var filterButtons: seq[tuple[flt: FlowValueDisplayFilter, el: dom.Element]] = @[]
  var filterGroupEl: dom.Element = nil

  var repaintFn: proc() = nil

  proc updateSwitcherActiveState() =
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
                  if currentMode == fdmLoopTimeline: "none" else: "inline-flex")

  if showModeTabs:
    let bar = fdmCreateEl("div", "ct-flow-editor-switcher")
    let modeGrp = fdmCreateEl("div", "ct-flow-switcher-group")
    modeGrp.setAttribute(cstring"role", cstring"tablist")
    proc onPickMode(targetMode: FlowDisplayMode) =
      if currentMode != targetMode:
        currentMode = targetMode
        updateSwitcherActiveState()
        if repaintFn != nil: repaintFn()
    for m in [fdmParallel, fdmMultiline, fdmInline, fdmLoopTimeline]:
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

  # Real CodeTracer IsoNim Editor host (same path as `mountNoirFlowIfExpressions`).
  let editorWrap = fdmCreateEl("div", "ct-flow-monaco-wrap")
  surface.appendChild(editorWrap)
  let editorVm = createEditorVM(store)
  let initPath =
    if currentMode == fdmLoopTimeline: tlScenario.path else: dispScenario.path
  let initStopLine =
    if currentMode == fdmLoopTimeline: tlScenario.stopLine else: dispScenario.stopLine
  editorVm.setCursor(initStopLine, 5)
  let host = mountIsoNimEditor(cast[isonim_dom.Element](editorWrap),
                               editorVm, scope, initPath, false, 0)
  isonim_dom.setAttribute(host, cstring"data-story-pending", cstring"monaco")

  # Floating full-value popover (inside editor surface, hidden until triggered).
  let popoverEl = fdmCreateEl("div", "ct-flow-full-value-popover")
  popoverEl.setAttribute(cstring"hidden", cstring"hidden")
  surface.appendChild(popoverEl)

  # Floating loop pixel-hover tooltip (inside editor surface, hidden until hover).
  let hoverTooltipEl = fdmCreateEl("div", "ct-flow-loop-hover-tooltip")
  hoverTooltipEl.setAttribute(cstring"hidden", cstring"hidden")
  surface.appendChild(hoverTooltipEl)

  # Synchronized bottom horizontal scrollbar rail (shown only when loop table overflows).
  let hscrollHost = fdmCreateEl("div", "ct-flow-loop-hscroll-bar")
  hscrollHost.setAttribute(cstring"hidden", cstring"hidden")
  let hscrollTrack = fdmCreateEl("div", "ct-flow-loop-table-scroll ct-flow-loop-hscroll-track")
  let hscrollSpacer = fdmCreateEl("div", "ct-flow-loop-hscroll-spacer")
  hscrollTrack.appendChild(hscrollSpacer)
  hscrollHost.appendChild(hscrollTrack)
  surface.appendChild(hscrollHost)

  var editor: MonacoEditor = nil
  var model: js = nil
  var baseDecoCollection: js = nil
  var inlineDecoCollection: js = nil
  var contentWidgets: seq[js] = @[]
  var viewZoneIds: seq[int] = @[]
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

  proc showHoverTooltip(varHit: LoopVarHoverResult; clientX, clientY: float) =
    if not varHit.base.hit:
      hideHoverTooltip()
      return
    let h = varHit.base
    # Position vertical hover cursor across all rows of this loop!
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
        fmt"Batch {h.parentIteration} · idx {h.iteration mod 16} (pass {h.iteration + 1}/64)"
      elif h.loopId == 1:
        fmt"Batch {h.iteration} ({h.iteration + 1}/4)"
      else:
        fmt"{h.loopLabel} · iter {h.iteration} ({h.iteration + 1}/48)"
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
      fdmText(hint, "Click strip to focus & expand loop")
      hoverTooltipEl.appendChild(hint)

    hoverTooltipEl.setAttribute(cstring"data-hover-loop", cstring($h.loopId))
    hoverTooltipEl.setAttribute(cstring"data-hover-iter", cstring($h.iteration))
    hoverTooltipEl.setAttribute(cstring"data-hover-var", cstring(varHit.variableName))
    hoverTooltipEl.removeAttribute(cstring"hidden")
    fdmPositionFloating(hoverTooltipEl, surface, clientX, clientY)

  proc clearOverlays() =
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
    hscrollHost.setAttribute(cstring"hidden", cstring"hidden")

  proc applyBaseDecorations(stopLn: int; isLoopScenario: bool) =
    var decs: seq[JsObject] = @[]
    # Execution line decoration (`on on-<stopLine>`).
    let execCls = cstring(executionLineClass(stopLn))
    decs.add(js{
      range: js{ startLineNumber: stopLn, startColumn: 1,
                 endLineNumber: stopLn, endColumn: 1 },
      options: js{ isWholeLine: true, className: execCls }
    })
    if not isLoopScenario:
      # Untaken `else` arm dimming on line 9 (`} else { rejected += 1; }`).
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
      # Condition highlight `debit <= 300` on line 7 (continuous range backdrop, zero token notches).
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
      # Condition highlight `deb <= 52` on line 9 of `batch_verifier.nr`.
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
  # Mode 1: Parallel Columns + Legends inside Monaco
  # -------------------------------------------------------------------------
  proc renderParallelMode() =
    var inputs: seq[FlowParallelLineInput] = @[]
    var annotatedLines: seq[int] = @[]
    for ln in dispScenario.lines:
      if ln.values.len > 0:
        inputs.add(FlowParallelLineInput(line: ln.line, sourceText: ln.text, values: ln.values))
        annotatedLines.add(ln.line)

    let contentW = float(editor.udContentWidth())
    let maxCodePx = float(editor.udMaxLineOffset(annotatedLines))
    let railLeftPx = int(ceil(maxCodePx)) + 6
    let availRight = max(320.0, contentW - float(railLeftPx) - 6.0)
    let valCap = if availRight < 420.0: 5 elif availRight < 520.0: 8 else: 12
    let grid = computeParallelColumnGrid(inputs, tabSize = 4, filter = currentFilter,
                                         maxValueChars = valCap)
    let cw = editor.reviewCharWidthPx(DefaultEditorFontSize)

    # Measure each column's exact widest glyph string so ZERO digits clip AND all
    # 7 columns fit cleanly inside a 746px component panel without clipping `debit` / `ok`.
    var colWidths: seq[int] = @[]
    for cIdx, col in grid.legend:
      var maxGlyphChars = col.name.len
      var hasTrunc = false
      var hasArrow = false
      for row in grid.rows:
        if cIdx < row.cells.len and row.cells[cIdx].present:
          let cell = row.cells[cIdx]
          let glyphChars =
            case cell.mode
            of fvmBeforeAndAfter:
              cell.beforeText.replace("…", ".").len + 1 + cell.afterText.replace("…", ".").len
            of fvmAfter:
              let aStr = if cell.afterText.len > 0: cell.afterText else: cell.displayText.replace("→", "")
              1 + aStr.replace("…", ".").len
            of fvmBefore:
              cell.displayText.replace("…", ".").len
          if glyphChars > maxGlyphChars:
            maxGlyphChars = glyphChars
          if cell.truncated:
            hasTrunc = true
          if cell.mode == fvmBeforeAndAfter or cell.mode == fvmAfter:
            hasArrow = true
      let eyePad = if hasTrunc: 16.0 else: 0.0
      let arrowPad = if hasArrow: 2.0 else: 0.0
      # Compact Parallel chip font is 0.68rem (~10.9px -> ~6.5px/char) + 12px cell+chip pad.
      let glyphPx = min(max(cw * 0.78, 6.4), 7.2)
      let desired = clamp(float(maxGlyphChars) * glyphPx + 14.0 + arrowPad + eyePad, 36.0, 152.0)
      colWidths.add(int(ceil(desired)))

    # 1. Column-header legend ViewZone right above the first evaluated line (after line 1).
    let legendZone = fdmCreateEl("div", "flow-view-zone ct-flow-parallel-legend-zone")
    let legendInner = fdmCreateEl("div", "ct-flow-parallel-legend-row")
    fdmSetStyle(legendInner, "left", $railLeftPx & "px")
    for i, col in grid.legend:
      let hdrCell = fdmCreateEl("div", "ct-flow-parallel-legend-cell")
      fdmSetStyle(hdrCell, "width", $colWidths[i] & "px")
      hdrCell.setAttribute(cstring"title", cstring(col.name))
      fdmText(hdrCell, col.name)
      legendInner.appendChild(hdrCell)
    legendZone.appendChild(legendInner)
    addZonesBatched(@[FlowZoneSpec(afterLine: 1, heightPx: 28, domNode: legendZone)])

    # Map annotated rows by line index so EVERY line in the body gets continuous
    # vertical column gridlines (never vanishing on unannotated lines!).
    var rowIdxByLine = initTable[int, int]()
    var minLine = int.high
    var maxLine = 0
    for rIdx, row in grid.rows:
      rowIdxByLine[row.line] = rIdx
      if row.line < minLine: minLine = row.line
      if row.line > maxLine: maxLine = row.line
    if minLine > maxLine:
      return
    let lastBodyLine = max(maxLine, dispScenario.lines.len)

    # 2. One Monaco ContentWidget per line across `minLine..lastBodyLine` aligned to `railLeftPx`.
    for lnNum in minLine .. lastBodyLine:
      let hostDiv = fdmCreateEl("div", "ct-flow-parallel-widget-host")
      let rowDiv = fdmCreateEl("div", "ct-flow-parallel-row")
      fdmSetStyle(rowDiv, "marginLeft", $railLeftPx & "px")
      rowDiv.setAttribute(cstring"data-flow-line", cstring($lnNum))
      let hasRow = rowIdxByLine.hasKey(lnNum)
      let rowIdx = if hasRow: rowIdxByLine[lnNum] else: -1
      for i in 0 ..< grid.legend.len:
        let slot = fdmCreateEl("div", "ct-flow-parallel-cell")
        fdmSetStyle(slot, "width", $colWidths[i] & "px")
        if hasRow and i < grid.rows[rowIdx].cells.len and grid.rows[rowIdx].cells[i].present:
          let cell = grid.rows[rowIdx].cells[i]
          let chip = buildValueChipDom(
            name = cell.name,
            displayText = cell.displayText,
            beforeText = cell.beforeText,
            afterText = cell.afterText,
            mode = cell.mode,
            changed = cell.changed,
            truncated = cell.truncated,
            fullValue = cell.fullText,
            tooltip = (if cell.truncated: cell.name & " = " & cell.fullText else: ""),
            includeName = false,
            onShowFull = showPopover)
          slot.appendChild(chip)
        rowDiv.appendChild(slot)
      hostDiv.appendChild(rowDiv)
      let wid = udContentWidget(cstring(fmt"ct-flow-par-{scope}-{lnNum}"),
                                hostDiv, lnNum)
      editor.udAddContentWidget(wid)
      contentWidgets.add(wid)

  # -------------------------------------------------------------------------
  # Mode 2: Multiline (1 Variable Per Separate Sub-Line, Rightmost-on-Top ->
  #         Leftmost-on-Bottom with Unobstructed Full-Height Connectors!)
  # -------------------------------------------------------------------------
  proc renderMultilineMode() =
    let cw = editor.reviewCharWidthPx(DefaultEditorFontSize)
    var zones: seq[FlowZoneSpec] = @[]
    const ZoneTopPad = 9
    const BoxH = 24
    const RowGap = 5
    const SubLineStride = BoxH + RowGap  # 29px per variable row
    const ZoneBottomPad = 9

    for ln in dispScenario.lines:
      if ln.values.len == 0:
        continue
      let anns = computeMultilineAnnotations(
        ln.text, ln.values, charWidthPx = cw, filter = currentFilter,
        maxValueChars = DefaultFlowInlineMaxChars, includeName = true)
      if anns.len == 0:
        continue

      let zoneH = ZoneTopPad + anns.len * SubLineStride - RowGap + ZoneBottomPad
      let zoneEl = fdmCreateEl("div", "flow-view-zone ct-flow-ml-zone")
      zoneEl.setAttribute(cstring"data-flow-line", cstring($ln.line))
      zoneEl.setAttribute(cstring"data-flow-var-count", cstring($anns.len))

      for ann in anns:
        let topPx = ZoneTopPad + ann.rowIndex * SubLineStride
        let subEl = fdmCreateEl("div", "ct-flow-ml-subline")
        subEl.setAttribute(cstring"data-flow-line", cstring($ln.line))
        subEl.setAttribute(cstring"data-flow-var", cstring(ann.name))
        subEl.setAttribute(cstring"data-flow-row-index", cstring($ann.rowIndex))
        subEl.setAttribute(cstring"data-flow-target-col", cstring($ann.targetCol))
        fdmSetStyle(subEl, "top", $topPx & "px")
        fdmSetStyle(subEl, "height", $BoxH & "px")

        # Exact pixel offset from Monaco directly below this variable token!
        let xPx =
          if ann.foundInSource:
            fdmGetOffsetForColumn(editor, ln.line, ann.targetCol + 1)
          else:
            fdmGetOffsetForColumn(editor, ln.line, ln.text.len + 1) + 16.0

        # True full-height vertical connector stem centered under 1-char tokens
        # (`min(tokenW/2, 10)`) starting 2px below the source line (clear of green
        # condition underlines) and reaching cleanly to the box top border.
        if ann.needsConnector:
          let stemOffset = min(float(ann.name.len) * cw * 0.5, 10.0)
          let stem = fdmCreateEl("div",
            "ct-flow-ml-connector" & (if ann.changed: " is-changed" else: ""))
          fdmSetStyle(stem, "left", fmt"{xPx + stemOffset:.1f}px")
          fdmSetStyle(stem, "top", "2px")
          fdmSetStyle(stem, "height", $(topPx - 1) & "px")
          stem.setAttribute(cstring"data-connector-var", cstring(ann.name))
          stem.setAttribute(cstring"data-connector-row", cstring($ann.rowIndex))
          zoneEl.appendChild(stem)

        let cellWrap = fdmCreateEl("div", "ct-flow-ml-cell-wrap")
        fdmSetStyle(cellWrap, "left", fmt"{xPx:.1f}px")
        cellWrap.setAttribute(cstring"data-flow-var", cstring(ann.name))
        cellWrap.setAttribute(cstring"data-flow-row-index", cstring($ann.rowIndex))

        let chip = buildValueChipDom(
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
  # Mode 3: Inline (Real Monaco Token-Level `after` `injectedText` Inlays!)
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

        # Refine right gap cleanly when followed by closing punctuation:
        # commas/semicolons stay snug, while closing brackets/parens keep slight air.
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

        # Match the EXACT cross-mode semantic palette:
        #   - Before→After: muted `before` + blue `→` + warm gold `after`
        #   - After write:  blue `→` + warm gold `after`
        #   - Before read:  muted `=` + crisp value
        case inlay.mode
        of fvmBeforeAndAfter:
          pushInlayPart(inlay.beforeText,
            "ct-flow-inline-inlay ct-flow-inline-changed ct-flow-inline-seg-l ct-flow-inline-seg-before" & truncCls)
          pushInlayPart("→",
            "ct-flow-inline-inlay ct-flow-inline-changed ct-flow-inline-seg-m ct-flow-inline-seg-arrow" & truncCls)
          pushInlayPart(inlay.afterText,
            "ct-flow-inline-inlay ct-flow-inline-changed ct-flow-inline-seg-r ct-flow-inline-seg-after" & truncCls & tightRightCls)
        of fvmAfter:
          pushInlayPart("→",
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
  # Mode 4: In-Editor Zoomable Loop-Iteration Table
  #   1) Native loop iteration slider stays on the loop header line
  #   2) Zoom indicator on the same slider line: `<` / `>` / `Fit` / type / drag
  #      (exponential drag curve with magnetic attractor around `Fit`)
  #   3) Multi-variable lines: compact labels right-aligned immediately before
  #      the columns, linked by non-crossing L-shaped dotted connectors (down
  #      from source variable -> right to label; rightmost on top, leftmost bottom)
  #   4) Single-variable lines: columns inline on the SAME code line (with or
  #      without variable indicator label depending on available horizontal space)
  #   5) Active/current iteration clearly highlighted in column styling!
  # -------------------------------------------------------------------------
  proc renderLoopTimelineMode() =
    let cw = editor.reviewCharWidthPx(DefaultEditorFontSize)
    let isLight = fdmIsLightTheme()
    let contentW = max(520.0, float(editor.udContentWidth()))

    # Measure widest code line across the loops (where the right-aligned table renders).
    var loopBodyLines: seq[int] = @[]
    for lp in tlScenario.loops:
      for ln in lp.firstLine .. lp.lastLine:
        if ln notin loopBodyLines:
          loopBodyLines.add(ln)
    if loopBodyLines.len == 0:
      for i in 1 .. tlScenario.sourceLines.len:
        loopBodyLines.add(i)
    let maxCodePx = float(editor.udMaxLineOffset(loopBodyLines))

    # First pass via shared ViewModel to gather variable sub-rows & layout metadata.
    let plan = computeMultilineLoopTableLayout(
      tlScenario.sourceLines,
      tlScenario.loops,
      focusedLoopId = focusedLoopId,
      zoomScale = zoomScale,
      editorContentWidthPx = contentW,
      charWidthPx = cw,
      railGapPx = 12.0,
      minLegiblePx = 68.0,
      minShrinkPx = 14.0)

    # Reserve clean space past the widest code line AND past the focused header
    # slider + zoom control (`minHeaderLeftPx`), and subtract Monaco's vertical
    # scrollbar width so the rightmost column & fade mask never touch the scrollbar.
    let minHeaderLeftPx = 294.0
    let tableStartPx = int(ceil(max(maxCodePx + 14.0, minHeaderLeftPx)))
    let scrollbarW = float(max(12, fdmGetVerticalScrollbarWidth(editor)))
    let tableViewportPx = max(220.0, contentW - float(tableStartPx) - scrollbarW - 10.0)

    let fitZoom = computeFitZoomScale(
      tlScenario.loops,
      focusedLoopId = focusedLoopId,
      viewportWidthPx = tableViewportPx,
      minLegiblePx = 68.0,
      minShrinkPx = 14.0)

    let timeline = computeZoomableLoopTimeline(
      tlScenario.loops,
      focusedLoopId = focusedLoopId,
      zoomScale = zoomScale,
      viewportWidthPx = tableViewportPx,
      minLegiblePx = 68.0,
      minShrinkPx = 14.0)

    let maxScroll = max(0.0, timeline.totalWidthPx - tableViewportPx)
    if tableScrollLeft > maxScroll:
      tableScrollLeft = maxScroll

    let isAtFit = abs(zoomScale - fitZoom) <= max(0.015 * fitZoom, 0.008)

    surface.setAttribute(cstring"data-focused-loop", cstring($timeline.focusedLoopId))
    surface.setAttribute(cstring"data-zoom-scale", cstring(fmt"{timeline.zoomScale:.3f}"))
    surface.setAttribute(cstring"data-fit-zoom", cstring(fmt"{fitZoom:.3f}"))
    surface.setAttribute(cstring"data-at-fit", cstring(if isAtFit: "true" else: "false"))
    surface.setAttribute(cstring"data-table-start-px", cstring($tableStartPx))

    proc findTrack(loopId: int): TimelineLoopTrack =
      for tr in timeline.tracks:
        if tr.loopId == loopId:
          return tr
      timeline.tracks[0]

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
      # Sync parent loop iteration when a nested child loop scrubs, and vice versa.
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
      # Keep active iteration scrolled into view if focused track overflows.
      let tr = findTrack(loopId)
      if tr.focused and clamped < tr.columns.len:
        let col = tr.columns[clamped]
        if col.xPx < tableScrollLeft:
          tableScrollLeft = max(0.0, col.xPx - 12.0)
        elif col.xPx + col.widthPx > tableScrollLeft + tableViewportPx:
          tableScrollLeft = min(maxScroll, col.xPx + col.widthPx - tableViewportPx + 12.0)
      if repaintFn != nil: repaintFn()

    proc stepActiveIter(loopId, delta: int) =
      for lp in tlScenario.loops:
        if lp.loopId == loopId:
          let cur = activeIterFor(loopId, lp.iterationCount)
          setActiveIter(loopId, cur + delta)
          return

    proc applyFocus(newLoopId: int) =
      if focusedLoopId != newLoopId:
        focusedLoopId = newLoopId
        editingZoom = false
        snappedToFitFeedback = false
        tableScrollLeft = 0.0
        if repaintFn != nil: repaintFn()

    proc applyZoomExact(nextZ: float; snapFb: bool = false) =
      let clamped = clamp(nextZ, TimelineMinZoom, TimelineMaxZoom)
      snappedToFitFeedback = snapFb
      if abs(clamped - zoomScale) > 1e-4 or snapFb:
        zoomScale = clamped
        if repaintFn != nil: repaintFn()

    proc applyZoomDelta(factor: float) =
      editingZoom = false
      let raw = clamp(zoomScale * factor, TimelineMinZoom, TimelineMaxZoom)
      # Snap cleanly to Fit when stepping across its neighborhood.
      let snap =
        if abs(ln(raw / fitZoom)) <= 0.06: (fitZoom, true)
        else: (raw, false)
      applyZoomExact(snap[0], snap[1])

    proc handleWheelZoom(deltaY: float) =
      if deltaY < 0.0: applyZoomDelta(1.16)
      elif deltaY > 0.0: applyZoomDelta(1.0 / 1.16)

    proc formatZoomPercent(z: float): string =
      let pct = int(round(z * 100.0))
      $pct & "%"

    # Helper to build the right-aligned iteration track (`ttValues` / `ttShrinked` / `ttContinuous`)
    # used identically by multi-variable ViewZone rows AND single-variable inline rows!
    proc buildIterationTrackDom(
        tr: TimelineLoopTrack;
        lpId: int;
        varName: string;
        perIterValues: seq[TimelineIterValue];
        activeIter: int;
        tableOverflows: bool): dom.Element =
      let scrollBox = fdmCreateEl("div",
        "ct-flow-loop-table-scroll ct-flow-loop-row-scroll" &
        (if tableOverflows: " is-overflowing" else: ""))
      fdmSetStyle(scrollBox, "left", $tableStartPx & "px")
      fdmSetStyle(scrollBox, "width", fmt"{tableViewportPx:.1f}px")

      let trackEl = fdmCreateEl("div", "ct-flow-loop-cells-track tier-" & $tr.tier)
      fdmSetStyle(trackEl, "width", fmt"{tr.totalWidthPx:.1f}px")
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
        let strip = fdmCreateEl("div", "ct-flow-loop-cont-strip")
        fdmSetStyle(strip, "width", fmt"{tr.totalWidthPx:.1f}px")
        fdmSetStyle(strip, "backgroundImage",
                    continuousStripGradient(tr, perIterValues, isLight))
        if tr.parentLoopId >= 0:
          let parentTr = findTrack(tr.parentLoopId)
          for pIdx in 1 ..< parentTr.columns.len:
            let divider = fdmCreateEl("span", "ct-flow-loop-cont-divider")
            fdmSetStyle(divider, "left", fmt"{parentTr.columns[pIdx].xPx:.1f}px")
            strip.appendChild(divider)
        # Persistent current-iteration marker needle on compressed strips!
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
        trackEl, tlScenario.loops, timeline, lpId, varName, tr.tier != ttValues,
        showHoverTooltip, hideHoverTooltip, applyFocus)

      scrollBox.appendChild(trackEl)
      fdmBindSyncScroll(surface, scrollBox,
        onScroll = proc(sl: float) = tableScrollLeft = sl,
        onZoomWheel = handleWheelZoom)
      scrollBox

    var zones: seq[FlowZoneSpec] = @[]
    const HeaderZoneH = 32
    const LoopZoneTopPad = 8
    const LoopBoxH = 22
    const LoopRowGap = 5
    const LoopSubLineStride = LoopBoxH + LoopRowGap  # 27px per multi-var sub-row
    const LoopZoneBottomPad = 9
    let tableOverflows = timeline.totalWidthPx > tableViewportPx + 2.0

    # 1. Loop Header ViewZone directly above each `for` line (`firstLine - 1`):
    #    - Proposal #1: Native loop iteration slider stays!
    #    - Proposal #2: Zoom level control on the SAME line (`<` / editable &
    #                   exponential-scrub numeric value / `>` / `Fit` attractor)
    #    - Proposal #5: Active iteration highlighted in the header columns!
    for lp in tlScenario.loops:
      let tr = findTrack(lp.loopId)
      let lpId = lp.loopId
      let activeIter = activeIterFor(lpId, lp.iterationCount)
      let zoneEl = fdmCreateEl("div",
        "flow-view-zone ct-flow-loop-hdr-zone" &
        (if tr.focused: " is-focused" else: "") &
        (if tr.stretched: " is-stretched" else: ""))
      zoneEl.setAttribute(cstring"data-loop-header-id", cstring($lpId))
      zoneEl.setAttribute(cstring"data-loop-tier", cstring($tr.tier))
      zoneEl.setAttribute(cstring"data-loop-focused", cstring(if tr.focused: "true" else: "false"))
      zoneEl.setAttribute(cstring"data-active-iter", cstring($activeIter))

      let srcLine =
        if lp.firstLine >= 1 and lp.firstLine <= tlScenario.sourceLines.len:
          tlScenario.sourceLines[lp.firstLine - 1]
        else: ""
      var indentCol = 0
      while indentCol < srcLine.len and srcLine[indentCol] == ' ':
        inc indentCol
      let indentPx = min(fdmGetOffsetForColumn(editor, lp.firstLine, indentCol + 1), 28.0)

      let ctrlWrap = fdmCreateEl("div", "ct-flow-loop-hdr-controls")
      fdmSetStyle(ctrlWrap, "left", fmt"{indentPx:.1f}px")
      fdmSetStyle(ctrlWrap, "maxWidth", fmt"{float(tableStartPx) - indentPx - 8.0:.1f}px")

      # Focus toggle dot/button
      let focusBtn = fdmCreateEl("button",
        "ct-flow-loop-focus-dot" & (if tr.focused: " is-focused" else: ""))
      focusBtn.setAttribute(cstring"type", cstring"button")
      focusBtn.setAttribute(cstring"data-focus-loop-btn", cstring($lpId))
      focusBtn.setAttribute(cstring"title",
        cstring(if tr.focused: "Focused loop" else: "Click to focus & expand this loop"))
      fdmText(focusBtn, if tr.focused: "●" else: "▸")
      bindLoopFocusClick(focusBtn, lpId, applyFocus)
      ctrlWrap.appendChild(focusBtn)

      # Proposal #1: Native CodeTracer Loop Iteration Slider!
      let sliderGrp = fdmCreateEl("div", "ct-flow-loop-slider-group")
      let prevBtn = fdmCreateEl("button", "ct-flow-slider-step-btn")
      prevBtn.setAttribute(cstring"type", cstring"button")
      prevBtn.setAttribute(cstring"title", cstring"Previous iteration")
      prevBtn.setAttribute(cstring"data-iter-step", cstring"prev")
      fdmText(prevBtn, "‹")
      bindLoopStepClick(prevBtn, lpId, -1, stepActiveIter)
      sliderGrp.appendChild(prevBtn)

      let sliderTrack = fdmCreateEl("div", "ct-flow-loop-slider-track")
      sliderTrack.setAttribute(cstring"role", cstring"slider")
      sliderTrack.setAttribute(cstring"aria-valuemin", cstring"1")
      sliderTrack.setAttribute(cstring"aria-valuemax", cstring($lp.iterationCount))
      sliderTrack.setAttribute(cstring"aria-valuenow", cstring($(activeIter + 1)))
      sliderTrack.setAttribute(cstring"data-loop-slider", cstring($lpId))
      let pct =
        if lp.iterationCount > 1: (float(activeIter) / float(lp.iterationCount - 1)) * 100.0
        else: 0.0
      let fillEl = fdmCreateEl("div", "ct-flow-loop-slider-fill")
      fdmSetStyle(fillEl, "width", fmt"{pct:.2f}%")
      let thumbEl = fdmCreateEl("div", "ct-flow-loop-slider-thumb")
      fdmSetStyle(thumbEl, "left", fmt"{pct:.2f}%")
      sliderTrack.appendChild(fillEl)
      sliderTrack.appendChild(thumbEl)
      bindLoopSliderEvents(sliderTrack, lpId, lp.iterationCount, setActiveIter)
      sliderGrp.appendChild(sliderTrack)

      let nextBtn = fdmCreateEl("button", "ct-flow-slider-step-btn")
      nextBtn.setAttribute(cstring"type", cstring"button")
      nextBtn.setAttribute(cstring"title", cstring"Next iteration")
      nextBtn.setAttribute(cstring"data-iter-step", cstring"next")
      fdmText(nextBtn, "›")
      bindLoopStepClick(nextBtn, lpId, 1, stepActiveIter)
      sliderGrp.appendChild(nextBtn)

      let iterReadout = fdmCreateEl("span", "ct-flow-slider-readout")
      iterReadout.setAttribute(cstring"data-loop-iter-readout", cstring($lpId))
      fdmText(iterReadout, fmt"{activeIter + 1}/{lp.iterationCount}")
      sliderGrp.appendChild(iterReadout)
      ctrlWrap.appendChild(sliderGrp)

      # Proposal #2: Zoom Level Indicator on the SAME slider line (focused loop)
      if tr.focused:
        let sep = fdmCreateEl("span", "ct-flow-hdr-sep")
        ctrlWrap.appendChild(sep)

        let zoomGrp = fdmCreateEl("div",
          "ct-flow-loop-zoom-control" &
          (if snappedToFitFeedback or isAtFit: " is-at-fit" else: ""))
        zoomGrp.setAttribute(cstring"data-zoom-control", cstring"true")

        let zLeft = fdmCreateEl("button", "ct-flow-zoom-btn")
        zLeft.setAttribute(cstring"type", cstring"button")
        zLeft.setAttribute(cstring"title", cstring"Zoom out")
        zLeft.setAttribute(cstring"data-zoom-action", cstring"out")
        fdmText(zLeft, "‹")
        fdmBindClick(zLeft, proc() = applyZoomDelta(1.0 / 1.25))
        zoomGrp.appendChild(zLeft)

        if editingZoom:
          let zInput = fdmCreateEl("input", "ct-flow-zoom-input")
          zInput.setAttribute(cstring"type", cstring"text")
          zInput.setAttribute(cstring"value", cstring(formatZoomPercent(zoomScale)))
          zInput.setAttribute(cstring"data-zoom-input", cstring"true")
          fdmBindZoomInput(zInput,
            onCommit = proc(rawVal: cstring) =
              editingZoom = false
              let parsed = parseZoomInput($rawVal, fitZoom)
              if parsed.ok:
                applyZoomExact(parsed.zoom, abs(parsed.zoom - fitZoom) <= 0.01)
              else:
                if repaintFn != nil: repaintFn(),
            onCancel = proc() =
              editingZoom = false
              if repaintFn != nil: repaintFn())
          zoomGrp.appendChild(zInput)
        else:
          let zScrub = fdmCreateEl("button",
            "ct-flow-zoom-scrub-val" & (if isAtFit: " is-at-fit" else: ""))
          zScrub.setAttribute(cstring"type", cstring"button")
          zScrub.setAttribute(cstring"data-zoom-scrub", cstring"true")
          zScrub.setAttribute(cstring"title",
            cstring"Drag horizontally to scrub zoom (exponential curve with Fit attractor), or click to type")
          fdmText(zScrub, formatZoomPercent(zoomScale))
          let startZ = zoomScale
          let curFitZ = fitZoom
          fdmBindZoomScrubber(zScrub,
            onScrubMove = proc(dx: float) =
              let res = computeScrubZoom(startZ, dx, curFitZ)
              zoomScale = res.zoom
              snappedToFitFeedback = res.snappedToFit
              fdmClearElement(zScrub)
              fdmText(zScrub, formatZoomPercent(res.zoom))
              if res.snappedToFit:
                fdmAddClass(zScrub, cstring"is-at-fit")
              else:
                fdmRemoveClass(zScrub, cstring"is-at-fit")
              if repaintFn != nil: repaintFn(),
            onScrubEnd = proc(dx: float) =
              let res = computeScrubZoom(startZ, dx, curFitZ)
              applyZoomExact(res.zoom, res.snappedToFit),
            onClickEdit = proc() =
              editingZoom = true
              if repaintFn != nil: repaintFn())
          zoomGrp.appendChild(zScrub)

        let zRight = fdmCreateEl("button", "ct-flow-zoom-btn")
        zRight.setAttribute(cstring"type", cstring"button")
        zRight.setAttribute(cstring"title", cstring"Zoom in")
        zRight.setAttribute(cstring"data-zoom-action", cstring"in")
        fdmText(zRight, "›")
        fdmBindClick(zRight, proc() = applyZoomDelta(1.25))
        zoomGrp.appendChild(zRight)

        let zFit = fdmCreateEl("button",
          "ct-flow-zoom-fit-btn" & (if isAtFit: " is-at-fit" else: ""))
        zFit.setAttribute(cstring"type", cstring"button")
        zFit.setAttribute(cstring"data-zoom-action", cstring"fit")
        zFit.setAttribute(cstring"title", cstring"Fit all iterations into viewport")
        fdmText(zFit, "Fit")
        let targetFit = fitZoom
        fdmBindClick(zFit, proc() =
          editingZoom = false
          tableScrollLeft = 0.0
          applyZoomExact(targetFit, true))
        zoomGrp.appendChild(zFit)

        ctrlWrap.appendChild(zoomGrp)

      zoneEl.appendChild(ctrlWrap)

      # Right side: aligned 1-column-per-iteration header ruler at `tableStartPx`!
      let scrollBox = fdmCreateEl("div",
        "ct-flow-loop-table-scroll ct-flow-loop-hdr-scroll" &
        (if tableOverflows: " is-overflowing" else: ""))
      fdmSetStyle(scrollBox, "left", $tableStartPx & "px")
      fdmSetStyle(scrollBox, "width", fmt"{tableViewportPx:.1f}px")

      let trackEl = fdmCreateEl("div", "ct-flow-loop-hdr-track tier-" & $tr.tier)
      fdmSetStyle(trackEl, "width", fmt"{tr.totalWidthPx:.1f}px")
      trackEl.setAttribute(cstring"data-loop-id", cstring($lpId))
      trackEl.setAttribute(cstring"data-loop-tier", cstring($tr.tier))

      case tr.tier
      of ttValues:
        for col in tr.columns:
          let isActiveCol = col.iteration == activeIter
          let hc = fdmCreateEl("div",
            "ct-flow-loop-hdr-cell" &
            (if isActiveCol: " is-active-iter" else: "") &
            (if tr.stretched: " is-stretched-cell" else: ""))
          fdmSetStyle(hc, "width", fmt"{col.widthPx:.2f}px")
          hc.setAttribute(cstring"data-iter-idx", cstring($col.iteration))
          let lbl = fdmCreateEl("span", "ct-flow-loop-hdr-cell-label")
          fdmText(lbl, iterHeaderLabel(lpId, col.iteration, col.parentIteration))
          hc.appendChild(lbl)
          bindLoopIterClick(hc, lpId, col.iteration, setActiveIter)
          trackEl.appendChild(hc)
      of ttShrinked:
        let stepEvery = max(1, int(ceil(28.0 / max(1.0, tr.columnWidthPx))))
        for col in tr.columns:
          let isActiveCol = col.iteration == activeIter
          let hc = fdmCreateEl("div",
            "ct-flow-loop-hdr-tick" & (if isActiveCol: " is-active-iter" else: ""))
          fdmSetStyle(hc, "width", fmt"{col.widthPx:.2f}px")
          if (col.iteration mod stepEvery) == 0:
            fdmText(hc, $col.iteration)
          bindLoopIterClick(hc, lpId, col.iteration, setActiveIter)
          trackEl.appendChild(hc)
      of ttContinuous:
        let bar = fdmCreateEl("div", "ct-flow-loop-hdr-continuous")
        fdmSetStyle(bar, "width", fmt"{tr.totalWidthPx:.1f}px")
        if lp.parentLoopId >= 0:
          let parentTr = findTrack(lp.parentLoopId)
          for pCol in parentTr.columns:
            let seg = fdmCreateEl("span", "ct-flow-loop-hdr-cont-seg")
            fdmSetStyle(seg, "width", fmt"{pCol.widthPx:.2f}px")
            let lbl = fdmCreateEl("span", "ct-flow-loop-hdr-cont-label")
            fdmText(lbl, "16 iters")
            seg.appendChild(lbl)
            bar.appendChild(seg)
        else:
          let seg = fdmCreateEl("span", "ct-flow-loop-hdr-cont-seg")
          fdmSetStyle(seg, "width", fmt"{tr.totalWidthPx:.1f}px")
          let lbl = fdmCreateEl("span", "ct-flow-loop-hdr-cont-label")
          fdmText(lbl, fmt"{lp.iterationCount} iters")
          seg.appendChild(lbl)
          bar.appendChild(seg)
        if activeIter >= 0 and activeIter < tr.columns.len:
          let actCol = tr.columns[activeIter]
          let needle = fdmCreateEl("span", "ct-flow-loop-active-marker")
          fdmSetStyle(needle, "left", fmt"{actCol.xPx + actCol.widthPx * 0.5:.1f}px")
          bar.appendChild(needle)
        trackEl.appendChild(bar)

      let hdrCursor = fdmCreateEl("div", "ct-flow-loop-hover-cursor")
      fdmSetStyle(hdrCursor, "display", "none")
      trackEl.appendChild(hdrCursor)
      hoverCursors.add((lpId, hdrCursor))

      bindLoopTrackEvents(
        trackEl, tlScenario.loops, timeline, lpId, "", true,
        showHoverTooltip, hideHoverTooltip, applyFocus)

      scrollBox.appendChild(trackEl)
      fdmBindSyncScroll(surface, scrollBox,
        onScroll = proc(sl: float) = tableScrollLeft = sl,
        onZoomWheel = handleWheelZoom)
      zoneEl.appendChild(scrollBox)

      zones.add(FlowZoneSpec(
        afterLine: max(0, lp.firstLine - 1),
        isLoopHeader: true,
        heightPx: HeaderZoneH,
        domNode: zoneEl))

    # 2. Variable rows:
    #    - Proposal #4: Single-variable lines render INLINE on the SAME code line
    #      via a Monaco ContentWidget (with or without indicator label based on space).
    #    - Proposal #3: Multi-variable lines open a ViewZone below `ln` with
    #      right-aligned labels immediately before `tableStartPx` and non-crossing
    #      L-shaped dotted connectors (down from source variable -> right to label).
    for lineLayout in plan.lines:
      let tr = findTrack(lineLayout.loopId)
      let lpId = lineLayout.loopId
      let ln = lineLayout.line
      let activeIter = activeIterFor(lpId, tr.iterationCount)

      if lineLayout.rows.len == 1:
        # Proposal #4: Single-variable line -> inline ContentWidget on the SAME code line!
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
        inlineRow.setAttribute(cstring"data-inline-indicator",
          cstring(if showLabel: "shown" else: "omitted"))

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
          let chip = fdmCreateEl("div", "ct-omni-value ct-flow-ed-chip ct-flow-loop-init-cell")
          let nameEl = fdmCreateEl("span", "ct-flow-loop-init-name")
          fdmText(nameEl, varName)
          chip.appendChild(nameEl)
          lblWrap.appendChild(chip)
          inlineRow.appendChild(lblWrap)

        let scrollBox = buildIterationTrackDom(
          tr, lpId, varName, row.perIterationValues, activeIter, tableOverflows)
        inlineRow.appendChild(scrollBox)
        hostDiv.appendChild(inlineRow)

        let wid = udContentWidget(cstring(fmt"ct-flow-loop-inline-{scope}-{ln}"),
                                  hostDiv, ln)
        editor.udAddContentWidget(wid)
        contentWidgets.add(wid)
      else:
        # Proposal #3: Multi-variable line -> ViewZone below `ln` with right-aligned
        # labels immediately before `tableStartPx` + non-crossing L-shaped dotted elbows!
        let zoneH = LoopZoneTopPad + lineLayout.rows.len * LoopSubLineStride - LoopRowGap + LoopZoneBottomPad
        let zoneEl = fdmCreateEl("div", "flow-view-zone ct-flow-ml-zone ct-flow-loop-var-zone")
        zoneEl.setAttribute(cstring"data-flow-line", cstring($ln))
        zoneEl.setAttribute(cstring"data-loop-id", cstring($lpId))
        zoneEl.setAttribute(cstring"data-flow-var-count", cstring($lineLayout.rows.len))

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

          # L-shaped dotted connector: drops straight down from the variable token
          # in line `ln` to this row's vertical center, then turns right straight
          # into the right-aligned variable label immediately before the columns!
          if row.foundInSource:
            let varX = fdmGetOffsetForColumn(editor, ln, row.targetCol + 1)
            let stemX = varX + min(float(varName.len) * cw * 0.5, 10.0)
            let rowCenterY = topPx + (LoopBoxH div 2)
            let elbowEnd = labelRightPx - chipEstW - 3.0
            let elbowW = max(6.0, elbowEnd - stemX)
            let elbow = fdmCreateEl("div", "ct-flow-loop-elbow")
            fdmSetStyle(elbow, "left", fmt"{stemX:.1f}px")
            fdmSetStyle(elbow, "top", "2px")
            fdmSetStyle(elbow, "width", fmt"{elbowW:.1f}px")
            fdmSetStyle(elbow, "height", $(rowCenterY - 2) & "px")
            elbow.setAttribute(cstring"data-connector-var", cstring(varName))
            elbow.setAttribute(cstring"data-connector-row", cstring($row.rowIndex))
            zoneEl.appendChild(elbow)

          # Variable label placed immediately before `tableStartPx` (right-aligned).
          let lblWrap = fdmCreateEl("div", "ct-flow-loop-label-wrap")
          fdmSetStyle(lblWrap, "left", fmt"{labelRightPx:.1f}px")
          lblWrap.setAttribute(cstring"data-flow-var", cstring(varName))
          lblWrap.setAttribute(cstring"data-flow-row-index", cstring($row.rowIndex))

          let initChip = fdmCreateEl("div", "ct-omni-value ct-flow-ed-chip ct-flow-loop-init-cell")
          let initName = fdmCreateEl("span", "ct-flow-loop-init-name")
          fdmText(initName, varName)
          initChip.appendChild(initName)
          lblWrap.appendChild(initChip)
          subEl.appendChild(lblWrap)

          let scrollBox = buildIterationTrackDom(
            tr, lpId, varName, row.perIterationValues, activeIter, tableOverflows)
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

    # 3. Synchronized non-overlapping footer horizontal scrollbar rail when focused
    #    table overflows viewport.
    if timeline.totalWidthPx > tableViewportPx + 4.0:
      let gutterOffset = fdmGetContentLeft(editor)
      fdmSetStyle(hscrollTrack, "left", $(gutterOffset + tableStartPx) & "px")
      fdmSetStyle(hscrollTrack, "width", fmt"{tableViewportPx:.1f}px")
      fdmSetStyle(hscrollSpacer, "width", fmt"{timeline.totalWidthPx:.1f}px")
      hscrollHost.removeAttribute(cstring"hidden")
    else:
      hscrollHost.setAttribute(cstring"hidden", cstring"hidden")

    fdmApplyScrollLeftAll(surface, tableScrollLeft)

  # -------------------------------------------------------------------------
  # Master Repaint (switches model text if needed + renders active mode)
  # -------------------------------------------------------------------------
  proc repaint() =
    if disposed or editor.isNil: return
    let isLoop = currentMode == fdmLoopTimeline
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
    of fdmParallel: renderParallelMode()
    of fdmMultiline: renderMultilineMode()
    of fdmInline: renderInlineMode()
    of fdmLoopTimeline: renderLoopTimelineMode()

  repaintFn = repaint

  # Bind bottom hscroll rail synchronization once.
  fdmBindSyncScroll(surface, hscrollTrack,
    onScroll = proc(sl: float) = tableScrollLeft = sl,
    onZoomWheel = proc(deltaY: float) =
      if currentMode == fdmLoopTimeline:
        let factor = if deltaY < 0.0: 1.16 else: 1.0 / 1.16
        let nextZoom = clamp(zoomScale * factor, TimelineMinZoom, TimelineMaxZoom)
        if abs(nextZoom - zoomScale) > 1e-4:
          zoomScale = nextZoom
          repaint())

  # Delegated click listener for truncated inline inlays inside Monaco.
  fdmBindInlinePopoverClick(cast[dom.Node](host), proc(key: cstring; x, y: float) =
    let k = $key
    if truncatedInlayMap.hasKey(k):
      showPopover(truncatedInlayMap[k], x, y))

  # Boot REAL Monaco editor asynchronously (identical path to `mountNoirFlowIfExpressions`).
  hooks.whenMonacoLoaded(proc() = hooks.whenFontsLoaded(
      DefaultEditorFontSize, cstring(CodeFontFamily), proc() =
    if disposed: return
    try:
      defineCodeTracerMonacoThemes()
    except:
      discard
    let theme = monacoThemeFor(hooks.storyAppTheme())
    let language = editorLanguageForPath(initPath, "rust")
    hooks.setMonacoTheme(cstring(theme))
    let initSource =
      if currentMode == fdmLoopTimeline: tlScenario.sourceLines.join("\n")
      else: scenarioSourceText(dispScenario)
    lastPaintedSource = initSource
    model = udCreateModel(cstring(initSource), cstring(language))
    let stopLn = initStopLine
    let options = js{
      model: model,
      readOnly: true,
      domReadOnly: true,
      theme: cstring(theme),
      automaticLayout: true,
      folding: false,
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
      hooks.setMonacoTheme(cstring(nextTheme))
      if currentMode == fdmLoopTimeline:
        repaint())

    discard fdmSetTimeout(proc() =
      if disposed: return
      repaint()
      hooks.afterNextFrame(proc() =
        if not disposed:
          isonim_dom.removeAttribute(host, cstring"data-story-pending")), 0)))

  return proc() =
    disposed = true
    if resizeTimerId != 0: fdmClearTimeout(resizeTimerId)
    fdmDisposeHandle(layoutDisposable)
    fdmDisposeHandle(themeDisposable)
    clearOverlays()
    if not editor.isNil: fdmDisposeEditor(editor)
    if not model.isNil: udDisposeModel(model)
    editorVm.dispose()
    container.innerHTML = ""
