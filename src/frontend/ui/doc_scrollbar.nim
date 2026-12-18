## ui/doc_scrollbar.nim — the code editor's vertical scrollbar, for a column
## that scrolls a stack of editors: the whole-commit diff document
## (`ui/unified_diff`), whose section editors are sized to their content and
## hide their own vertical bars, so the column is what scrolls.
##
## The column's own (browser) bar is hidden (`.ct-doc-scrolled`) and this
## draws the editor's in its place (D-59): a 12px strip (`ScrollbarPx`) on the
## right with an 8px thumb flush with the edge, which doubles in thickness,
## fades to 40% and takes its hover colour while the pointer is within
## `ScrollbarNearPx` of the edge or the thumb is dragged (text_editor.styl,
## `.ct-doc-scrollbar`). Drag the thumb, or press the track to bring the
## thumb's middle there and keep dragging — the editor's rules.
##
## Light on purpose: the thumb is placed at most once a frame, from a passive
## `scroll` listener and a ResizeObserver (a section growing to its content
## moves everything below it); the pointer's distance to the edge is measured
## against a box read once as it enters and again only after a resize, so a
## move costs no layout read; and the class that grows the thumb changes only
## when the pointer crosses the line.

import std/[jsffi, math]
from ./shared_editor import ScrollbarPx, ScrollbarNearPx

proc createDiv(): JsObject {.importjs: "document.createElement('div')".}
proc rectOf(e: JsObject): JsObject {.importjs: "#.getBoundingClientRect()".}
proc jsNum(v: JsObject): float {.importjs: "Number(#)".}
proc isNilOrUndef(v: JsObject): bool {.importjs: "(# == null)".}
proc listen(e: JsObject; name: cstring; cb: proc(ev: JsObject))
  {.importjs: "#.addEventListener(#, #)".}
proc listenPassive(e: JsObject; name: cstring; cb: proc(ev: JsObject))
  {.importjs: "#.addEventListener(#, #, {passive: true})".}
proc listenWindow(name: cstring; cb: proc(ev: JsObject))
  {.importjs: "window.addEventListener(#, #, true)".}
proc unlistenWindow(name: cstring; cb: proc(ev: JsObject))
  {.importjs: "window.removeEventListener(#, #, true)".}
proc requestFrame(cb: proc()) {.importjs: "requestAnimationFrame(#)".}
proc observeResize(cb: proc()): JsObject
  {.importjs: "(typeof ResizeObserver === 'function' ? new ResizeObserver(#) : null)".}
proc observeChildren(cb: proc(); target: JsObject)
  {.importjs: "(new MutationObserver(#)).observe(#, {childList: true})".}
proc observeEach(observer, parent: JsObject)
  {.importjs: "(function(o, p) { if (!o) return; o.observe(p); for (var i = 0; i < p.children.length; i++) o.observe(p.children[i]); })(#, #)".}
proc setStyle(e: JsObject; name, value: cstring)
  {.importjs: "#.style.setProperty(#, #)".}
proc addClass(e: JsObject; name: cstring) {.importjs: "#.classList.add(#)".}
proc removeClass(e: JsObject; name: cstring) {.importjs: "#.classList.remove(#)".}
proc mirrorScrolling(scroller, track: JsObject)
  {.importjs: "(function(s, t) { s.ctScrollMirrors = (s.ctScrollMirrors || []).concat([t]); })(#, #)".}

const MinThumbPx = 20.0
  ## The editor's shortest thumb (`shared_editor.render`).

type DocScrollbar = ref object
  scroller, host, track, thumb: JsObject
  queued, near, dragging: bool
  right: float
    ## The host's right edge on screen; NaN until read.

proc place(s: DocScrollbar) =
  ## The thumb's length and place from the column's scroll; the track hides
  ## while everything fits.
  s.queued = false
  let total = jsNum(s.scroller.scrollHeight)
  let view = jsNum(s.scroller.clientHeight)
  if total <= view + 1.0 or view <= 0.0:
    s.track.setStyle("display", "none")
    return
  s.track.setStyle("display", "block")
  let thumbH = min(view, max(MinThumbPx, view * view / total))
  let top = (view - thumbH) * jsNum(s.scroller.scrollTop) / (total - view)
  s.thumb.setStyle("height", cstring($thumbH & "px"))
  s.thumb.setStyle("top", cstring($top & "px"))

proc schedule(s: DocScrollbar) =
  if s.queued: return
  s.queued = true
  requestFrame(proc() = s.place())

proc setNear(s: DocScrollbar; near: bool) =
  if near == s.near: return
  s.near = near
  if near: s.host.addClass("ct-near-vbar")
  else: s.host.removeClass("ct-near-vbar")

proc attachDocScrollbar*(scroller, host: JsObject) =
  ## Draw the editor's scrollbar over `scroller`'s right edge, inside `host`
  ## (its positioned parent, as tall as it).
  if scroller.isNilOrUndef or host.isNilOrUndef: return
  let s = DocScrollbar(scroller: scroller, host: host, right: NaN)
  s.track = createDiv()
  s.track.addClass("ct-doc-scrollbar")
  s.track.setStyle("width", cstring($ScrollbarPx & "px"))
  s.track.setStyle("display", "none")
  s.thumb = createDiv()
  s.thumb.addClass("ct-doc-scrollbar-thumb")
  discard s.track.appendChild(s.thumb)
  discard host.appendChild(s.track)
  scroller.addClass("ct-doc-scrolled")
  host.addClass("ct-doc-scrollbar-host")
  # Lit with the column while the wheel scrolls it (ui_js.nim's listener).
  mirrorScrolling(scroller, s.track)

  scroller.listenPassive("scroll", proc(ev: JsObject) = s.schedule())
  let resized = observeResize(proc() =
    s.right = NaN
    s.schedule())
  observeEach(resized, scroller)
  observeChildren(proc() =
    observeEach(resized, scroller)
    s.schedule(), scroller)

  host.listen("mousemove", proc(ev: JsObject) =
    if s.right.isNaN: s.right = jsNum(rectOf(host).right)
    let toRight = s.right - jsNum(ev.clientX)
    s.setNear(toRight >= 0.0 and toRight <= float(ScrollbarNearPx)))
  host.listen("mouseenter", proc(ev: JsObject) = s.right = NaN)
  host.listen("mouseleave", proc(ev: JsObject) = s.setNear(false))

  s.track.listen("mousedown", proc(ev: JsObject) =  # ir1-gate: gesture (document scrollbar scrub)
    if int(jsNum(ev.button)) != 0: return
    let view = jsNum(scroller.clientHeight)
    let total = jsNum(scroller.scrollHeight)
    if total <= view: return
    discard ev.preventDefault()
    discard ev.stopPropagation()
    let trackTop = jsNum(rectOf(s.track).top)
    let thumbRect = rectOf(s.thumb)
    let thumbH = jsNum(thumbRect.height)
    let y0 = jsNum(ev.clientY)
    var grab = y0 - jsNum(thumbRect.top)
    proc scrollTo(clientY: float) =
      let curView = jsNum(scroller.clientHeight)
      let curTotal = jsNum(scroller.scrollHeight)
      let range = max(1.0, curView - thumbH)
      let rel = clamp(clientY - trackTop - grab, 0.0, range)
      scroller.scrollTop = rel / range * max(0.0, curTotal - curView)
    if y0 < jsNum(thumbRect.top) or y0 > jsNum(thumbRect.bottom):
      grab = thumbH / 2.0
      scrollTo(y0)
    s.dragging = true
    s.track.addClass("dragging")
    var onMove, onUp: proc(e: JsObject)
    onMove = proc(e: JsObject) = scrollTo(jsNum(e.clientY))
    onUp = proc(e: JsObject) =
      s.dragging = false
      s.track.removeClass("dragging")
      unlistenWindow("mousemove", onMove)
      unlistenWindow("mouseup", onUp)
    listenWindow("mousemove", onMove)
    listenWindow("mouseup", onUp))
  s.schedule()
