## ui/panel_scrollbars.nim — every pane's scrollbar drawn as the code
## editor's (D-59; Nikolay, 2026-12-18): a 12px strip on the right
## (`ScrollbarPx`) and a 14px strip along the bottom (`HScrollbarPx`), an 8px
## thumb flush with the edge that doubles in thickness, fades to 40% and takes
## its hover colour while the pointer is within `ScrollbarNearPx` of that edge
## or the thumb is dragged (`.ct-panel-scrollbar`, text_editor.styl). Drag the
## thumb, or press the track to bring the thumb's middle there and keep
## dragging — the editor's rules. The strip is drawn OVER the pane's content,
## as the editor's is, so a row's background (a selected row) runs on under
## it to the pane's edge.
##
## Which areas: every element inside a pane (a docked pane's `.lm_content`, a
## drawer's `.auto-hide-standalone-container`) that scrolls by CSS
## (`overflow: auto | scroll`) and is not one of the small things that keep
## the browser's bar: a menu, a dropdown, a popover or tooltip, a text field,
## a code editor (it draws its own), the terminal, an area whose bar is hidden
## on purpose (`scrollbar-width: none`), or an area smaller than
## `MinAreaPx` in either direction. A list pane's scrubber (the Event Log,
## the Call Trace, the Terminal Output: `list_scrubber_dom`) keeps its own
## track, which list_scrubber.styl draws the same way; this only tells it when
## the pointer is near (`ct-near`).
##
## Light on purpose. Areas are found by one MutationObserver per pane, whose
## callback only asks for a pass on the next frame; a pass looks at the
## elements added since the last one (an element is judged once). A bar is
## placed at most once a frame, from a passive `scroll` listener, a
## ResizeObserver and the pane's mutations; the pointer's distance to the
## edge is measured against a box read as it enters and after a resize, so a
## move costs no layout read; and a class changes only when the pointer
## crosses the line. New panes are looked for every `PaneScanMs`, and not
## while the window is hidden.

import std/[jsffi, math]
from ./shared_editor import ScrollbarPx, HScrollbarPx, ScrollbarNearPx

const
  MinThumbPx = 20.0
    ## The editor's shortest thumb (`shared_editor.render`).
  MinAreaPx = 48.0
    ## Smaller than this either way, an area keeps the browser's bar: a
    ## small component, not a pane's list.
  PaneScanMs = 1500

proc jsNum(v: JsObject): float {.importjs: "Number(#)".}
proc isNilOrUndef(v: JsObject): bool {.importjs: "(# == null)".}
proc createDiv(cls: cstring): JsObject
  {.importjs: "(function(c){var d=document.createElement('div');d.className=c;return d;})(#)".}
proc rectOf(e: JsObject): JsObject {.importjs: "#.getBoundingClientRect()".}
proc listen(e: JsObject; name: cstring; cb: proc(ev: JsObject))
  {.importjs: "#.addEventListener(#, #)".}
proc listenPassive(e: JsObject; name: cstring; cb: proc(ev: JsObject))
  {.importjs: "#.addEventListener(#, #, {passive: true})".}
proc listenWindow(name: cstring; cb: proc(ev: JsObject))
  {.importjs: "window.addEventListener(#, #, true)".}
proc unlistenWindow(name: cstring; cb: proc(ev: JsObject))
  {.importjs: "window.removeEventListener(#, #, true)".}
proc requestFrame(cb: proc()) {.importjs: "requestAnimationFrame(#)".}
proc everyMs(cb: proc(); ms: int) {.importjs: "setInterval(#, #)".}
proc windowHidden(): bool {.importjs: "(document.hidden === true)".}
proc newResizeObserver(cb: proc()): JsObject
  {.importjs: "(typeof ResizeObserver === 'function' ? new ResizeObserver(#) : null)".}
proc observeSize(observer, target: JsObject)
  {.importjs: "(function(o, t) { if (o) o.observe(t); })(#, #)".}
proc observeAdded(target: JsObject; cb: proc(added: JsObject))
  {.importjs: """(function(t, cb) {
    new MutationObserver(function(records) {
      var added = [];
      for (var i = 0; i < records.length; i++) {
        var nodes = records[i].addedNodes;
        for (var j = 0; j < nodes.length; j++)
          if (nodes[j].nodeType === 1) added.push(nodes[j]);
      }
      cb(added);
    }).observe(t, {childList: true, subtree: true});
  })(#, #)""".}
proc setStyle(e: JsObject; name, value: cstring)
  {.importjs: "#.style.setProperty(#, #)".}
proc addClass(e: JsObject; name: cstring) {.importjs: "#.classList.add(#)".}
proc removeClass(e: JsObject; name: cstring) {.importjs: "#.classList.remove(#)".}
proc hasClass(e: JsObject; name: cstring): bool {.importjs: "#.classList.contains(#)".}
proc contains(outer, inner: JsObject): bool
  {.importjs: "(function(o, i) { return i != null && o.contains(i); })(#, #)".}
proc mirrorScrolling(scroller, track: JsObject)
  {.importjs: "(function(s, t) { (s.ctScrollMirrors = s.ctScrollMirrors || []).push(t); })(#, #)".}
proc scrubberTracks(scroller: JsObject): JsObject
  {.importjs: "((#.ctScrollMirrors || []).filter(function(t) { return t.classList.contains('ct-list-scrubber') || t.classList.contains('ct-hscrubber'); }))".}

proc scrollAxes(el: JsObject): int
  {.importjs: """(function(e) {
    var cs = getComputedStyle(e);
    if (cs.scrollbarWidth === 'none') return 0;
    var y = cs.overflowY === 'auto' || cs.overflowY === 'scroll';
    var x = cs.overflowX === 'auto' || cs.overflowX === 'scroll';
    return (y ? 1 : 0) + (x ? 2 : 0);
  })(#)""".}
  ## Which axes `el` scrolls by CSS: 1 vertical, 2 horizontal; 0 when its
  ## bar is hidden on purpose (`scrollbar-width: none`).
proc mayScroll(el: JsObject): bool
  {.importjs: "(' TEXTAREA INPUT SELECT SPAN A B I EM STRONG CODE LABEL BUTTON IMG svg path g use BR OPTION '.indexOf(' ' + #.tagName + ' ') < 0)".}
  ## Elements that are never a pane's list (inline text, a form field, an
  ## icon) are skipped before their style is read.
proc isExcluded(el: JsObject): bool
  {.importjs: "(#.closest(" & "'" & ".monaco-editor, .ct-shared-editor, .xterm, [role=menu], [role=listbox], [role=tooltip], [role=combobox], [role=dialog], [role=menubar], [contenteditable=true], [class*=dropdown], [class*=menu], [class*=popover], [class*=tooltip], [class*=autocomplete], [class*=suggest], [class*=picker], .value-expanded" & "'" & ") != null)".}
proc elementsUnder(el: JsObject): JsObject
  {.importjs: "(function(e) { var all = Array.prototype.slice.call(e.querySelectorAll('*')); all.unshift(e); return all; })(#)".}
proc jsLen(a: JsObject): int {.importjs: "#.length".}
proc at(a: JsObject; i: int): JsObject {.importjs: "#[#]".}
proc seenBefore(el: JsObject): bool
  {.importjs: "(function(e) { var s = window.__ctPanelBarsSeen || (window.__ctPanelBarsSeen = new WeakSet()); if (s.has(e)) return true; s.add(e); return false; })(#)".}
proc panesIn(): JsObject
  {.importjs: "Array.prototype.slice.call(document.querySelectorAll(" & "'.lm_content, .auto-hide-standalone-container'" & "))".}

type
  Axis = enum axV, axH
  Bar = ref object
    axis: Axis
    track, thumb: JsObject
    near, dragging: bool
  PanelScrollbar = ref object
    scroller, layer: JsObject
    bars: array[Axis, Bar]
    queued, active: bool
    right, bottom: float
      ## The area's right and bottom edges on screen; NaN until read.
  ScrubberWatch = ref object
    scroller: JsObject
    right, bottom: float

proc strip(a: Axis): int =
  if a == axV: ScrollbarPx else: HScrollbarPx

proc place(p: PanelScrollbar) =
  ## Each bar's track over the area's edge, inside the pane, and its thumb at
  ## the view; a bar shows only while its axis overflows, and the area keeps
  ## the browser's bar while it is too small to be a pane's list.
  p.queued = false
  if not p.scroller.isConnected.to(bool):
    for b in p.bars:
      if not b.isNil: b.track.setStyle("display", "none")
    return
  let cw = jsNum(p.scroller.clientWidth)
  let chh = jsNum(p.scroller.clientHeight)
  let big = cw >= MinAreaPx and chh >= MinAreaPx
  if big != p.active:
    p.active = big
    if big: p.scroller.addClass("ct-panel-scrolled")
    else: p.scroller.removeClass("ct-panel-scrolled")
  let sr = rectOf(p.scroller)
  let lr = rectOf(p.layer)
  let left = jsNum(sr.left) - jsNum(lr.left)
  let top = jsNum(sr.top) - jsNum(lr.top)
  let showV = big and not p.bars[axV].isNil and
              jsNum(p.scroller.scrollHeight) > chh + 1.0
  let showH = big and not p.bars[axH].isNil and
              jsNum(p.scroller.scrollWidth) > cw + 1.0
  if not p.bars[axV].isNil:
    let b = p.bars[axV]
    if not showV:
      b.track.setStyle("display", "none")
    else:
      let view = chh
      let total = jsNum(p.scroller.scrollHeight)
      let trackH = view - (if showH: float(HScrollbarPx) else: 0.0)
      let thumbH = min(trackH, max(MinThumbPx, trackH * view / total))
      let thumbTop = (trackH - thumbH) * jsNum(p.scroller.scrollTop) / (total - view)
      b.track.setStyle("display", "block")
      b.track.setStyle("left", cstring($(left + cw - float(ScrollbarPx)) & "px"))
      b.track.setStyle("top", cstring($top & "px"))
      b.track.setStyle("height", cstring($trackH & "px"))
      b.thumb.setStyle("height", cstring($thumbH & "px"))
      b.thumb.setStyle("top", cstring($thumbTop & "px"))
  if not p.bars[axH].isNil:
    let b = p.bars[axH]
    if not showH:
      b.track.setStyle("display", "none")
    else:
      let view = cw
      let total = jsNum(p.scroller.scrollWidth)
      let trackW = view - (if showV: float(ScrollbarPx) else: 0.0)
      let thumbW = min(trackW, max(MinThumbPx, trackW * view / total))
      let thumbLeft = (trackW - thumbW) * jsNum(p.scroller.scrollLeft) / (total - view)
      b.track.setStyle("display", "block")
      b.track.setStyle("left", cstring($left & "px"))
      b.track.setStyle("top", cstring($(top + chh - float(HScrollbarPx)) & "px"))
      b.track.setStyle("width", cstring($trackW & "px"))
      b.thumb.setStyle("width", cstring($thumbW & "px"))
      b.thumb.setStyle("left", cstring($thumbLeft & "px"))

proc schedule(p: PanelScrollbar) =
  if p.queued: return
  p.queued = true
  requestFrame(proc() = p.place())

proc setNear(b: Bar; near: bool) =
  if b.isNil or near == b.near: return
  b.near = near
  if near: b.track.addClass("ct-near")
  else: b.track.removeClass("ct-near")

proc trackNear(p: PanelScrollbar; ev: JsObject) =
  if p.right.isNaN:
    let r = rectOf(p.scroller)
    p.right = jsNum(r.right)
    p.bottom = jsNum(r.bottom)
  let toRight = p.right - jsNum(ev.clientX)
  let toBottom = p.bottom - jsNum(ev.clientY)
  p.bars[axV].setNear(toRight >= 0.0 and toRight <= float(ScrollbarNearPx))
  p.bars[axH].setNear(toBottom >= 0.0 and toBottom <= float(ScrollbarNearPx))

proc startDrag(p: PanelScrollbar; b: Bar; ev: JsObject) =
  ## The editor's scrub: on the thumb, drag it; on the track, bring the
  ## thumb's middle there, then drag.
  if int(jsNum(ev.button)) != 0: return
  let vertical = b.axis == axV
  let view = if vertical: jsNum(p.scroller.clientHeight) else: jsNum(p.scroller.clientWidth)
  let total = if vertical: jsNum(p.scroller.scrollHeight) else: jsNum(p.scroller.scrollWidth)
  if total <= view: return
  discard ev.preventDefault()
  discard ev.stopPropagation()
  let tr = rectOf(b.track)
  let th = rectOf(b.thumb)
  let trackStart = if vertical: jsNum(tr.top) else: jsNum(tr.left)
  let trackLen = if vertical: jsNum(tr.height) else: jsNum(tr.width)
  let thumbStart = if vertical: jsNum(th.top) else: jsNum(th.left)
  let thumbLen = if vertical: jsNum(th.height) else: jsNum(th.width)
  let at0 = if vertical: jsNum(ev.clientY) else: jsNum(ev.clientX)
  var grab = at0 - thumbStart
  proc scrollTo(at: float) =
    let curView = if vertical: jsNum(p.scroller.clientHeight) else: jsNum(p.scroller.clientWidth)
    let curTotal = if vertical: jsNum(p.scroller.scrollHeight) else: jsNum(p.scroller.scrollWidth)
    let range = max(1.0, trackLen - thumbLen)
    let rel = clamp(at - trackStart - grab, 0.0, range)
    let value = rel / range * max(0.0, curTotal - curView)
    if vertical: p.scroller.scrollTop = value
    else: p.scroller.scrollLeft = value
  if at0 < thumbStart or at0 > thumbStart + thumbLen:
    grab = thumbLen / 2.0
    scrollTo(at0)
  b.dragging = true
  b.track.addClass("dragging")
  var onMove, onUp: proc(e: JsObject)
  onMove = proc(e: JsObject) =
    scrollTo(if vertical: jsNum(e.clientY) else: jsNum(e.clientX))
  onUp = proc(e: JsObject) =
    b.dragging = false
    b.track.removeClass("dragging")
    unlistenWindow("mousemove", onMove)
    unlistenWindow("mouseup", onUp)
  listenWindow("mousemove", onMove)
  listenWindow("mouseup", onUp)

proc newBar(p: PanelScrollbar; axis: Axis): Bar =
  let b = Bar(axis: axis)
  b.track = createDiv(if axis == axV: cstring"ct-panel-scrollbar vertical"
                      else: cstring"ct-panel-scrollbar horizontal")
  b.track.setStyle("display", "none")
  if axis == axV: b.track.setStyle("width", cstring($strip(axis) & "px"))
  else: b.track.setStyle("height", cstring($strip(axis) & "px"))
  b.thumb = createDiv("ct-panel-scrollbar-thumb")
  discard b.track.appendChild(b.thumb)
  discard p.layer.appendChild(b.track)
  mirrorScrolling(p.scroller, b.track)
  let bar = b
  b.track.listen("mousedown", proc(ev: JsObject) =  # ir1-gate: gesture (pane scrollbar scrub)
    p.startDrag(bar, ev))
  b.track.listen("mouseenter", proc(ev: JsObject) = bar.setNear(true))
  b.track.listen("mouseleave", proc(ev: JsObject) =
    if not p.scroller.contains(ev.relatedTarget): bar.setNear(false))
  b

proc attach(scroller, layer: JsObject; v, h: bool) =
  let p = PanelScrollbar(scroller: scroller, layer: layer, right: NaN, bottom: NaN)
  if v: p.bars[axV] = p.newBar(axV)
  if h: p.bars[axH] = p.newBar(axH)
  scroller.listenPassive("scroll", proc(ev: JsObject) = p.schedule())
  let resized = newResizeObserver(proc() =
    p.right = NaN
    p.schedule())
  resized.observeSize(scroller)
  resized.observeSize(layer)
  scroller.observeAdded(proc(added: JsObject) = p.schedule())
  scroller.listen("mouseenter", proc(ev: JsObject) = p.right = NaN)
  scroller.listen("mousemove", proc(ev: JsObject) = p.trackNear(ev))
  scroller.listen("mouseleave", proc(ev: JsObject) =
    for b in p.bars:
      if not b.isNil and not b.track.contains(ev.relatedTarget): b.setNear(false))
  p.schedule()

proc watchScrubber(scroller: JsObject) =
  ## A list pane's scrubber draws its own track: only say when the pointer
  ## is near it.
  let w = ScrubberWatch(scroller: scroller, right: NaN, bottom: NaN)
  proc setNear(track: JsObject; near: bool) =
    if near == track.hasClass("ct-near"): return
    if near: track.addClass("ct-near")
    else: track.removeClass("ct-near")
  scroller.listen("mouseenter", proc(ev: JsObject) = w.right = NaN)
  scroller.listen("mousemove", proc(ev: JsObject) =
    if w.right.isNaN:
      let r = rectOf(scroller)
      w.right = jsNum(r.right)
      w.bottom = jsNum(r.bottom)
    let tracks = scrubberTracks(scroller)
    for i in 0 ..< tracks.jsLen:
      let t = tracks.at(i)
      let d = if t.hasClass("ct-list-scrubber"): w.right - jsNum(ev.clientX)
              else: w.bottom - jsNum(ev.clientY)
      setNear(t, d >= 0.0 and d <= float(ScrollbarNearPx)))
  scroller.listen("mouseleave", proc(ev: JsObject) =
    let tracks = scrubberTracks(scroller)
    for i in 0 ..< tracks.jsLen:
      let t = tracks.at(i)
      if not t.contains(ev.relatedTarget): setNear(t, false))
  let resized = newResizeObserver(proc() = w.right = NaN)
  resized.observeSize(scroller)

proc consider(el, pane: JsObject) =
  ## Judge `el` once: a pane's scrolling area gets the editor's bar.
  # Cheapest first: most elements added are rows and their text, which do
  # not scroll, so only an element that scrolls pays for the ancestor test.
  if el == pane or not el.mayScroll or el.seenBefore: return
  if el.hasClass("ct-panel-scrollbar") or el.hasClass("ct-panel-scrollbar-thumb"):
    return
  let axes = el.scrollAxes
  let v = (axes and 1) != 0
  let h = (axes and 2) != 0
  if not (v or h) or el.isExcluded: return
  if el.hasClass("ct-scrubbed") or el.hasClass("ct-hscrubbed"):
    watchScrubber(el)
    return
  attach(el, pane, v, h)

proc scanAdded(pane, added: JsObject) =
  for i in 0 ..< added.jsLen:
    let all = elementsUnder(added.at(i))
    for j in 0 ..< all.jsLen:
      consider(all.at(j), pane)

proc watchPane(pane: JsObject) =
  if pane.seenBefore: return
  var pending: seq[JsObject] = @[]
  var queued = false
  let paneEl = pane
  proc flush() =
    queued = false
    let batch = pending
    pending = @[]
    for added in batch: scanAdded(paneEl, added)
  observeAdded(pane, proc(added: JsObject) =
    if added.jsLen == 0: return
    pending.add added
    if not queued:
      queued = true
      requestFrame(flush))
  let all = elementsUnder(pane)
  for j in 0 ..< all.jsLen:
    consider(all.at(j), pane)

proc findPanes() =
  if windowHidden(): return
  let panes = panesIn()
  for i in 0 ..< panes.jsLen:
    watchPane(panes.at(i))

proc startPanelScrollbars*() =
  ## Look for panes now and every `PaneScanMs`; each pane, once found, is
  ## watched for areas added to it.
  findPanes()
  everyMs(findPanes, PaneScanMs)
