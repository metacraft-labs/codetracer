## views/list_scrubber_dom.nim — PLAT-51: a list pane's scrollbar SCRUBBER on
## the desktop (Electron and the web build), over the pane's own scroll
## container (Scrollbar-Scrubbers.md §4, "Desktop": the pane's virtual-scroll
## container, sized from the total; pointer events on the track replacing the
## default page step; a tick for the current position).
##
## The model is the shared `viewmodels/scrollbar_scrubber.nim` — the same one
## the terminal and GPUI project onto cells and pixels. This module projects it
## onto a DOM track drawn over the container's right edge (the container's own
## scrollbar is hidden: `.ct-scrubbed`), and feeds a press's y back as the
## model's fraction. It moves the VIEW (the container's `scrollTop`); a click
## on a ROW is what moves the debugger.
##
## Used by the Event Log (`ui/event_log.nim`, over DataTables' Scroller body),
## the Call Trace (`views/isonim_calltrace_view.nim`) and the Terminal Output
## pane's line view (`views/isonim_terminal_output_view.nim`).
##
## For a Playwright reader the track carries its model as attributes:
## `data-ct-scrub-total`, `-first`, `-visible`, `-current`, and the thumb's
## `data-ct-thumb-top` / `-px`; `window.__ctScrubberJumps` counts the view
## moves the scrubber made (a test bounds a drag's fetches against them).
##
## PLAT-70 (Horizontal-Overflow.md §4): the text panes' overflow-only
## HORIZONTAL bar is this module's too (`attachHorizontalScrubber`) — the
## same model on the column axis (`viewmodels/horizontal_scroll`), drawn as
## the vertical track is, along the container's bottom, only while its
## content is wider than it; a press centres, a held thumb follows, and the
## square where it meets a vertical track belongs to neither. The browser's
## own horizontal wheel / touchpad scroll stays authoritative; when Electron
## leaves `scrollLeft` unchanged, this module supplies the same movement on
## the next frame. Shift + the vertical wheel is routed explicitly so it can
## never move the pane's rows, and the bar follows either route.

import std/math
from isonim/core/owner import onCleanup

import ../viewmodels/scrollbar_scrubber
import ../viewmodels/horizontal_scroll

when defined(js):
  import std/jsffi

  type
    ListScrubberDom* = ref object
      container*: JsObject
        ## The element that scrolls.
      host*: JsObject
        ## The element the track is placed in (made `position: relative`).
      track, thumb, mark: JsObject
      total*: proc(): int
        ## The WHOLE population (never the rows the pane holds).
      current*: proc(): int
        ## The row of the current recording position, -1 for none.
      rowHeight*: proc(): float
        ## One row's height in px (measured; the scroll offset ÷ it is the
        ## first visible row).
      totalKnown*: proc(): bool
      firstVisible*: proc(): int
        ## Optional: the first row shown, for a container whose scroll offset
        ## is not `row * rowHeight` (DataTables' Scroller scales it).
      visibleRows*: proc(): int
        ## Optional, with `firstVisible`: how many rows show.
      jumpTo*: proc(row: int)
        ## Optional: bring `row` to the top of the view, for such a container.
      onSeek*: proc(absoluteRow: int)
        ## Optional: seek the replay to the event at `absoluteRow` (absolute
        ## index in the full population). Called on each drag move and on a
        ## track click, so the scrubber drives the debug cursor — not just
        ## the view's scroll position.
      visibleHeight*: proc(): int
        ## Optional: how much of the container is not covered by the pane's
        ## own chrome (the event log's footer overlaps its body) — the track
        ## is that tall, so every pixel of it takes a press.
      dragging: bool
      lastShown: int8
      lastTop, lastHeight, lastThumbTop, lastThumbLen: int
      lastTotal, lastFirst, lastVisible, lastCurrent, lastMarkTop: int
      lastFits, lastKnown: bool

  const
    MinThumbPx = 20
    MarkPx = 3
    VTrackPx = 12
      ## The vertical track's thickness: the code editor's strip
      ## (`ScrollbarPx`, D-59), which `list_scrubber.styl` gives it (0.75rem).
    HTrackPx = 14
      ## The horizontal bar's: the editor's bottom strip (`HScrollbarPx`;
      ## 0.875rem). Both are read where a bar is laid out beside the other:
      ## the vertical track's row lost to the bar, the corner square neither
      ## takes.

  proc createDiv(cls: cstring): JsObject
    {.importjs: "(function(c){const d=document.createElement('div');d.className=c;return d;})(#)".}
  proc appendChildJs(parent, child: JsObject) {.importjs: "#.appendChild(#)".}
  proc setStyleJs(el: JsObject; name, value: cstring)
    {.importjs: "#.style.setProperty(#, #)".}
  proc setAttrJs(el: JsObject; name, value: cstring)
    {.importjs: "#.setAttribute(#, #)".}
  proc addClassJs(el: JsObject; cls: cstring) {.importjs: "#.classList.add(#)".}
  proc addScrollMirror(container, track: JsObject) {.importjs:
    "(function(c,t){(c.ctScrollMirrors = c.ctScrollMirrors || []).push(t);})(#, #)".}
    ## The track lights with its pane while the pane is scrolled by the
    ## wheel or keyboard (`ct-scrolling`, ui_js.nim's scroll listener).
  proc scrollTopOf(el: JsObject): float {.importjs: "(#.scrollTop || 0)".}
  proc setScrollTop(el: JsObject; v: float) {.importjs: "#.scrollTop = #".}
  proc clientHeightOf(el: JsObject): float {.importjs: "(#.clientHeight || 0)".}
  proc isConnectedJs(el: JsObject): bool {.importjs: "(function(e){return !!(e && e.isConnected);})(#)".}
  proc offsetTopIn(el, host: JsObject): float {.importjs:
    "(function(e,h){const a=e.getBoundingClientRect(),b=h.getBoundingClientRect();return a.top-b.top;})(#,#)".}
  proc trackTopOf(el: JsObject): float {.importjs: "#.getBoundingClientRect().top".}
  proc clientYOf(ev: JsObject): float {.importjs: "(#.clientY || 0)".}
  proc buttonOf(ev: JsObject): int {.importjs: "(#.button || 0)".}
  proc stopEv(ev: JsObject) {.importjs:
    "(function(e){e.preventDefault();e.stopPropagation();})(#)".}
  proc listen(el: JsObject; name: cstring; handler: proc(ev: JsObject))
    {.importjs: "#.addEventListener(#, #)".}
  proc listenWheel(el: JsObject; handler: proc(ev: JsObject))
    {.importjs: "#.addEventListener('wheel', #, {passive:false})".}
  proc listenDoc(name: cstring; handler: proc(ev: JsObject))
    {.importjs: "document.addEventListener(#, #)".}
  proc unlistenDoc(name: cstring; handler: proc(ev: JsObject))
    {.importjs: "document.removeEventListener(#, #)".}
  proc setIntervalJs(handler: proc(); ms: int): int {.importjs: "setInterval(#, #)".}
  proc clearIntervalJs(id: int) {.importjs: "clearInterval(#)".}
  proc rafJs(handler: proc()) {.importjs: "requestAnimationFrame(#)".}

  proc everyMs(handler: proc(); ms: int) =
    ## Run `handler` every `ms` for as long as the reactive root the scrubber
    ## was attached in lives. A pane's view is rendered inside a root its host
    ## disposes when the pane goes (`ui/panel_host.nim`: a GoldenLayout
    ## container destroyed, a pane rendered again over another tab's
    ## session); without the cleanup each of those left an interval running
    ## for the life of the page, refreshing a detached track from the
    ## ViewModel of a pane that no longer exists. Attached outside any root,
    ## the interval runs for the page's life, as it always did.
    let id = setIntervalJs(handler, ms)
    onCleanup(proc() = clearIntervalJs(id))
  proc countJump() {.importjs:
    "(window.__ctScrubberJumps = (window.__ctScrubberJumps || 0) + 1)".}

  proc scrollHeightOf(el: JsObject): float {.importjs: "(#.scrollHeight || 0)".}

  proc model(s: ListScrubberDom): ScrubberModel =
    let rowH = max(1.0, s.rowHeight())
    let total = s.total()
    # ROUNDED: a view 23.96 rows tall shows 24 rows' worth (measured: the
    # call trace's 599 px over 25 px rows, the last call fully in view when
    # the floor said 23 and left the thumb a row short of the track's end).
    let visible = if s.visibleRows.isNil:
                    max(1, int(round(s.container.clientHeightOf() / rowH)))
                  else: max(1, s.visibleRows())
    # A view scrolled to its END shows the population's last rows, though
    # its offset is a fraction of a row short of `(total - visible) * rowH`
    # when the view's height is not a whole number of rows: the first row
    # is then the one that puts the LAST row in view, not the floor of the
    # offset (which would leave the thumb a row short of the track's end).
    let c = s.container
    let atEnd = c.scrollHeightOf() > c.clientHeightOf() and
                c.scrollTopOf() + c.clientHeightOf() >= c.scrollHeightOf() - 1.0
    let first =
      if atEnd: max(0, total - visible)
      # ROUNDED, not floored: a jump to row `k` sets the offset to
      # `k * rowH`, which the container may hand back a fraction of a pixel
      # short (measured: the call trace read row 579 after a jump to 580).
      elif s.firstVisible.isNil: int(round(c.scrollTopOf() / rowH))
      else: s.firstVisible()
    scrubberModel(total, first, visible, s.current(),
                  totalKnown = s.totalKnown())

  proc projection(s: ListScrubberDom; m: ScrubberModel):
      tuple[model: ScrubberModel, physical: bool] =
    # Rounded row capacity can cover the population while part of its final
    # row is still clipped. Project that real excess in pixels, without
    # inventing a different logical row count (including for one tall row).
    let c = s.container
    if m.totalKnown and m.total > 0 and m.visible >= m.total and
       c.scrollHeightOf() > c.clientHeightOf():
      let total = max(1, int(ceil(c.scrollHeightOf())))
      let visible = max(1, int(c.clientHeightOf()))
      let atEnd = c.scrollTopOf() + c.clientHeightOf() >=
                  c.scrollHeightOf() - 1.0
      let first = if atEnd: max(0, total - visible)
                  else: max(0, int(round(c.scrollTopOf())))
      (scrubberModel(total, first, visible), true)
    else:
      (m, false)

  proc hbarShown(el: JsObject): bool {.importjs:
    "(#.getAttribute('data-ct-hbar') === '1')".}

  proc trackHeight(s: ListScrubberDom): int =
    let full = max(1, int(s.container.clientHeightOf()))
    # PLAT-70 (HO-7): a horizontal bar along the bottom keeps its row; the
    # corner square is neither track's.
    let bar = if s.container.hbarShown: HTrackPx else: 0
    if s.visibleHeight.isNil: max(1, full - bar)
    else: max(1, min(full - bar, s.visibleHeight()))

  proc refresh*(s: ListScrubberDom) =
    ## Place the track over the container, the thumb at the view, the mark
    ## at "now". A container that is not shown (another view of the pane)
    ## shows no track.
    if not s.container.isConnectedJs():
      return
    # Read all layout geometry BEFORE any style/attribute writes to avoid
    # forced synchronous layout thrashing, and skip DOM writes when unchanged.
    if s.container.clientHeightOf() < 2.0:
      if s.lastShown != -1:
        s.lastShown = -1
        s.track.setStyleJs("display", "none")
      return
    let m = s.model()
    let h = s.trackHeight()
    let topPx = int(s.container.offsetTopIn(s.host))
    let projected = s.projection(m).model
    let span = projected.thumbSpan(h, MinThumbPx)
    # Nothing to scroll — every row is in view — shows no thumb, as the
    # app-wide scrollbar shows none; the track stays for the "now" mark.
    let fits = projected.totalKnown and projected.visible >= projected.total
    let f = m.currentFraction
    let markTop = if f < 0.0: -1 else: min(h - MarkPx, int(f * float(h)))
    if s.lastShown == 1 and s.lastTop == topPx and s.lastHeight == h and
        s.lastThumbTop == span.start and s.lastThumbLen == span.length and
        s.lastTotal == m.total and s.lastFirst == m.firstVisible and
        s.lastVisible == m.visible and s.lastCurrent == m.current and
        s.lastKnown == m.totalKnown and s.lastFits == fits and
        s.lastMarkTop == markTop:
      return
    s.lastShown = 1
    s.lastTop = topPx
    s.lastHeight = h
    s.lastThumbTop = span.start
    s.lastThumbLen = span.length
    s.lastTotal = m.total
    s.lastFirst = m.firstVisible
    s.lastVisible = m.visible
    s.lastCurrent = m.current
    s.lastKnown = m.totalKnown
    s.lastFits = fits
    s.lastMarkTop = markTop
    s.track.setStyleJs("display", "block")
    s.track.setStyleJs("top", cstring($topPx & "px"))
    s.track.setStyleJs("height", cstring($h & "px"))
    s.thumb.setStyleJs("display", if fits: cstring"none" else: cstring"block")
    s.thumb.setStyleJs("top", cstring($span.start & "px"))
    s.thumb.setStyleJs("height", cstring($span.length & "px"))
    s.track.setAttrJs("data-ct-scrub-total", cstring($m.total))
    s.track.setAttrJs("data-ct-scrub-first", cstring($m.firstVisible))
    s.track.setAttrJs("data-ct-scrub-visible", cstring($m.visible))
    s.track.setAttrJs("data-ct-scrub-current", cstring($m.current))
    s.track.setAttrJs("data-ct-scrub-known", cstring($m.totalKnown))
    s.thumb.setAttrJs("data-ct-thumb-top", cstring($span.start))
    s.thumb.setAttrJs("data-ct-thumb-px", cstring($span.length))
    if markTop < 0:
      s.mark.setStyleJs("display", "none")
    else:
      s.mark.setStyleJs("display", "block")
      s.mark.setStyleJs("top", cstring($markTop & "px"))

  proc moveViewTo(s: ListScrubberDom; firstRow: int; physical = false) =
    ## The VIEW to `firstRow` — the container's scroll, which the pane's own
    ## scroll handling turns into a window fetch.
    countJump()
    if physical:
      # CSSOM sizes are rounded, while the browser's scroll range can retain
      # fractional pixels. Let the browser clamp an endpoint request so the
      # last row is fully visible; interior positions keep their pixel offset.
      if firstRow > 0 and firstRow >= s.projection(s.model()).model.maxFirstVisible:
        s.container.setScrollTop(s.container.scrollHeightOf())
      else:
        s.container.setScrollTop(float(firstRow))
    elif s.jumpTo.isNil:
      # THE END IS THE END of the scroll range, not `firstRow` rows down. A
      # view that is not a whole number of rows tall counts as the ROUNDED
      # number of rows (see `model`), so `maxFirstVisible * rowH` can stop a
      # fraction of a row short of the range's end, the last row cut off
      # (measured on the Terminal Output: 613 px over 24 px rows counted as
      # 26, a press at the track's end stopped 11 px short, the output's
      # last line under the pane's bottom edge). Asked for the range's end,
      # the container clamps to exactly the offset that shows the last row.
      if firstRow > 0 and firstRow >= s.model().maxFirstVisible:
        s.container.setScrollTop(s.container.scrollHeightOf())
      else:
        s.container.setScrollTop(float(firstRow) * max(1.0, s.rowHeight()))
    else:
      s.jumpTo(firstRow)
    s.refresh()

  proc attachListScrubber*(container, host: JsObject;
                           total, current: proc(): int;
                           rowHeight: proc(): float;
                           totalKnown: proc(): bool = nil;
                           paneId = "";
                           firstVisible: proc(): int = nil;
                           visibleRows: proc(): int = nil;
                           jumpTo: proc(row: int) = nil;
                           visibleHeight: proc(): int = nil;
                           onSeek: proc(absoluteRow: int) = nil): ListScrubberDom =
    ## Draw a scrubber over `container` inside `host`, and route its presses.
    ## `onSeek`, when provided, is called with the absolute row index on every
    ## drag-move and on a track click, so the caller can seek the replay cursor
    ## in addition to scrolling the view.
    let s = ListScrubberDom(container: container, host: host, total: total,
                            current: current, rowHeight: rowHeight,
                            totalKnown: (if totalKnown.isNil:
                                           proc(): bool = true
                                         else: totalKnown),
                            firstVisible: firstVisible,
                            visibleRows: visibleRows, jumpTo: jumpTo,
                            onSeek: onSeek,
                            visibleHeight: visibleHeight)
    container.addClassJs("ct-scrubbed")
    host.setStyleJs("position", "relative")
    s.track = createDiv("ct-list-scrubber")
    s.thumb = createDiv("ct-list-scrubber-thumb")
    s.mark = createDiv("ct-list-scrubber-mark")
    s.track.setAttrJs("data-ct-list-scrubber", cstring(paneId))
    # The track's width is the app-wide scrollbar's (`list_scrubber.styl`).
    s.mark.setStyleJs("height", cstring($MarkPx & "px"))
    s.track.appendChildJs(s.thumb)
    s.track.appendChildJs(s.mark)
    host.appendChildJs(s.track)
    container.addScrollMirror(s.track)
    var grab = 0.0
    var onMove: proc(ev: JsObject)
    var onUp: proc(ev: JsObject)
    onMove = proc(ev: JsObject) =
      if not s.dragging:
        return
      let h = s.trackHeight()
      let y = ev.clientYOf() - s.track.trackTopOf() - grab
      let m = s.model()
      # §3.3: the thumb follows the pointer — its start at the pointer less
      # where on the thumb it was grabbed.
      let p = s.projection(m)
      s.moveViewTo(p.model.dragTo(y / float(h)), p.physical)
      # Seek the replay to the event under the pointer, not just scroll the
      # view.  `y + grab` recovers the pointer's raw Y (before grab is
      # subtracted), i.e. the fraction the pointer is at on the track.
      if not s.onSeek.isNil:
        let pointerFraction = trackFractionAt(int(y + grab), h)
        s.onSeek(p.model.rowAtFraction(pointerFraction))
    onUp = proc(ev: JsObject) =
      s.dragging = false
      unlistenDoc("mousemove", onMove)
      unlistenDoc("mouseup", onUp)
    s.track.listen("mousedown", proc(ev: JsObject) =  # ir1-gate: gesture (the scrub)
      if ev.buttonOf() != 0:
        return
      ev.stopEv()
      let h = s.trackHeight()
      let y = ev.clientYOf() - s.track.trackTopOf()
      let m = s.model()
      let p = s.projection(m)
      let span = p.model.thumbSpan(h, MinThumbPx)
      if y >= float(span.start) and y < float(span.start + span.length):
        # §3.3: a drag of the thumb.
        s.dragging = true
        grab = y - float(span.start)
        listenDoc("mousemove", onMove)
        listenDoc("mouseup", onUp)
      else:
        # §3.2: a click on the track JUMPS there (the row at the fraction
        # centred), instead of the platform's page-by-page step.
        let f = trackFractionAt(int(y), h)
        s.moveViewTo(p.model.clickAt(f), p.physical)
        if not s.onSeek.isNil:
          s.onSeek(p.model.rowAtFraction(f)))
    container.listen("scroll", proc(ev: JsObject) = s.refresh())
    # The total and "now" change without a scroll (a filter, a move): the
    # track follows them.
    everyMs(proc() = s.refresh(), 250)
    s.refresh()
    s


  # -------------------------------------------------------------------------
  # PLAT-70: a text pane's horizontal bar (Horizontal-Overflow.md §4)
  # -------------------------------------------------------------------------

  type
    HorizontalScrubberDom* = ref object
      container*: JsObject
        ## The element that scrolls sideways (`overflow-x: auto`, its own
        ## horizontal scrollbar hidden by `.ct-hscrubbed`).
      host*: JsObject
      track, thumb: JsObject
      grab: float
      dragging: bool
      wheelPending: bool
      wheelStart, pendingWheelPixels: float
        ## Horizontal device deltas collected until the browser has had one
        ## frame to apply its native scroll. See `queueWheelFallback`.
      verticalTrack*: bool
        ## A vertical scrubber shares the container's right edge: the bar
        ## stops short of it, leaving the corner square to neither.
      lastShown: int8
      lastLeft, lastTop, lastWidth, lastThumbLeft, lastThumbLen: int
      lastContent, lastViewport, lastScrollLeft: int

  proc scrollLeftOf(el: JsObject): float {.importjs: "(#.scrollLeft || 0)".}
  proc setScrollLeft(el: JsObject; v: float) {.importjs: "#.scrollLeft = #".}
  proc scrollWidthOf(el: JsObject): float {.importjs: "(#.scrollWidth || 0)".}
  proc clientWidthOf(el: JsObject): float {.importjs: "(#.clientWidth || 0)".}
  proc offsetLeftIn(el, host: JsObject): float {.importjs:
    "(function(e,h){const a=e.getBoundingClientRect(),b=h.getBoundingClientRect();return a.left-b.left;})(#,#)".}
  proc trackLeftOf(el: JsObject): float {.importjs: "#.getBoundingClientRect().left".}
  proc clientXOf(ev: JsObject): float {.importjs: "(#.clientX || 0)".}
  proc wheelDeltaXOf(ev: JsObject): float {.importjs: "(#.deltaX || 0)".}
  proc wheelDeltaYOf(ev: JsObject): float {.importjs: "(#.deltaY || 0)".}
  proc wheelDeltaModeOf(ev: JsObject): int {.importjs: "(#.deltaMode || 0)".}
  proc shiftKeyOf(ev: JsObject): bool {.importjs: "(#.shiftKey === true)".}
  proc removeAttrJs(el: JsObject; name: cstring) {.importjs: "#.removeAttribute(#)".}

  proc horizontalViewOf(container: JsObject): HorizontalView =
    ## A scroll container as the shared model sees it, in pixels: the
    ## content's width, the view's, how far it is scrolled.
    result = HorizontalView(contentCols: int(container.scrollWidthOf()),
                            leftCol: int(round(container.scrollLeftOf())))
    result.setViewport(int(container.clientWidthOf()))

  proc view(s: HorizontalScrubberDom): HorizontalView =
    s.container.horizontalViewOf()

  proc barWidth(s: HorizontalScrubberDom): int =
    max(1, int(s.container.clientWidthOf()) -
           (if s.verticalTrack: VTrackPx else: 0))

  proc refresh*(s: HorizontalScrubberDom) =
    ## The bar exists only while the content is wider than the container
    ## (HO-1); the thumb where the model says; the attributes a reader of
    ## the DOM reads the model from.
    if not s.container.isConnectedJs():
      return
    let v = s.view
    let ch = s.container.clientHeightOf()
    if not v.overflows or ch < 2.0:
      if s.lastShown != -1:
        s.lastShown = -1
        s.track.setStyleJs("display", "none")
        s.container.removeAttrJs("data-ct-hbar")
      return
    let w = s.barWidth
    let topPx = int(s.container.offsetTopIn(s.host) + ch - float(HTrackPx))
    let leftPx = int(s.container.offsetLeftIn(s.host))
    let span = v.barModel.thumbSpan(w, MinThumbPx)
    if s.lastShown == 1 and s.lastLeft == leftPx and s.lastTop == topPx and
        s.lastWidth == w and s.lastThumbLeft == span.start and
        s.lastThumbLen == span.length and s.lastContent == v.contentCols and
        s.lastViewport == v.viewportCols and s.lastScrollLeft == v.leftCol:
      return
    s.lastShown = 1
    s.lastLeft = leftPx
    s.lastTop = topPx
    s.lastWidth = w
    s.lastThumbLeft = span.start
    s.lastThumbLen = span.length
    s.lastContent = v.contentCols
    s.lastViewport = v.viewportCols
    s.lastScrollLeft = v.leftCol
    s.container.setAttrJs("data-ct-hbar", "1")
    s.track.setStyleJs("display", "block")
    s.track.setStyleJs("left", cstring($leftPx & "px"))
    s.track.setStyleJs("top", cstring($topPx & "px"))
    s.track.setStyleJs("width", cstring($w & "px"))
    s.thumb.setStyleJs("left", cstring($span.start & "px"))
    s.thumb.setStyleJs("width", cstring($span.length & "px"))
    s.track.setAttrJs("data-ct-hscrub-content", cstring($v.contentCols))
    s.track.setAttrJs("data-ct-hscrub-viewport", cstring($v.viewportCols))
    s.track.setAttrJs("data-ct-hscrub-left", cstring($v.leftCol))
    s.thumb.setAttrJs("data-ct-thumb-left", cstring($span.start))
    s.thumb.setAttrJs("data-ct-thumb-px", cstring($span.length))

  proc moveTo(s: HorizontalScrubberDom; v: HorizontalView) =
    ## The VIEW to `v.leftCol` — the container's scroll, and nothing else
    ## (HO-4).
    s.container.setScrollLeft(float(v.leftCol))
    s.refresh()

  proc columnPxOf(el: JsObject): float {.importjs: """
    (function(e){
      // A column of the TEXT, in the font its lines are drawn in: the
      // output lines set their own face (`.terminal-line` is SpaceMono),
      // which is not the scroll container's, and a column measured in the
      // container's face moved Terminal Output five of its columns a step
      // where that face is narrower (CI's fonts), not six.
      const line = e.querySelector('.terminal-line, .build-stdout, .build-stderr');
      const s = document.createElement('span');
      s.textContent = 'MMMMMMMMMM';
      s.style.visibility = 'hidden'; s.style.position = 'absolute';
      s.style.whiteSpace = 'pre';
      if (line) {
        const cs = getComputedStyle(line);
        s.style.fontFamily = cs.fontFamily; s.style.fontSize = cs.fontSize;
        s.style.fontWeight = cs.fontWeight; s.style.fontStyle = cs.fontStyle;
        s.style.letterSpacing = cs.letterSpacing;
      }
      e.appendChild(s);
      const w = s.getBoundingClientRect().width / 10;
      e.removeChild(s);
      return w > 0 ? w : 8;
    })(#)""".}

  proc wheelPixels(container, ev: JsObject; delta: float): float =
    ## WheelEvent deltas are pixels, lines or pages. Keep pixel-mode native
    ## semantics; a line-mode notch is §4.3's six columns, and a page-mode
    ## report is one viewport.
    case ev.wheelDeltaModeOf()
    of 1: delta * float(WheelColumns) * container.columnPxOf()
    of 2: delta * container.clientWidthOf()
    else: delta

  proc scrollByWheel(s: HorizontalScrubberDom; pixels: float): bool =
    ## The DOM view is measured in pixels. Keep a fine touchpad report from
    ## rounding to no movement while still using the shared view's clamp.
    if pixels == 0.0:
      return false
    let rounded = int(round(pixels))
    let step = if rounded != 0: rounded elif pixels > 0.0: 1 else: -1
    var v = s.view
    result = v.scrollBy(step)
    if result:
      s.moveTo(v)

  proc queueWheelFallback(s: HorizontalScrubberDom; pixels: float) =
    ## Give Chromium one frame to perform its native horizontal scroll. Real
    ## devices keep the browser's acceleration and diagonal-axis behaviour;
    ## Electron's synthetic/macOS path, which can leave `scrollLeft` at the
    ## old value, receives the accumulated device delta exactly once.
    if not s.wheelPending:
      s.wheelPending = true
      s.wheelStart = s.container.scrollLeftOf()
      rafJs(proc() =
        let pending = s.pendingWheelPixels
        let start = s.wheelStart
        s.wheelPending = false
        s.pendingWheelPixels = 0.0
        if s.container.scrollLeftOf() == start:
          discard s.scrollByWheel(pending)
        else:
          s.refresh())
    s.pendingWheelPixels += pixels

  proc attachHorizontalScrubber*(container, host: JsObject; paneId = "";
                                 verticalTrack = false): HorizontalScrubberDom =
    ## Draw the overflow-only horizontal bar along `container`'s bottom
    ## inside `host`, and route its presses.
    let s = HorizontalScrubberDom(container: container, host: host,
                                  verticalTrack: verticalTrack)
    # The container's own HORIZONTAL bar is hidden (`.ct-hscrubbed`); its
    # vertical one stays unless a list scrubber also hides it.
    container.addClassJs("ct-hscrubbed")
    container.setStyleJs("overflow-x", "auto")
    host.setStyleJs("position", "relative")
    s.track = createDiv("ct-hscrubber")
    s.thumb = createDiv("ct-hscrubber-thumb")
    s.track.setAttrJs("data-ct-hscrubber", cstring(paneId))
    s.track.appendChildJs(s.thumb)
    host.appendChildJs(s.track)
    container.addScrollMirror(s.track)
    var onMove: proc(ev: JsObject)
    var onUp: proc(ev: JsObject)
    onMove = proc(ev: JsObject) =
      if not s.dragging:
        return
      let w = s.barWidth
      var v = s.view
      let x = int(ev.clientXOf() - s.track.trackLeftOf() - s.grab)
      # §4.2: the thumb follows the pointer — its start where the pointer
      # is, less where on the thumb it was grabbed.
      discard v.dragThumb(trackFractionAt(clamp(x, 0, w - 1), w))
      s.moveTo(v)
    onUp = proc(ev: JsObject) =
      s.dragging = false
      unlistenDoc("mousemove", onMove)
      unlistenDoc("mouseup", onUp)
    s.track.listen("mousedown", proc(ev: JsObject) =  # ir1-gate: gesture (the scrub)
      if ev.buttonOf() != 0:
        return
      ev.stopEv()
      let w = s.barWidth
      let x = ev.clientXOf() - s.track.trackLeftOf()
      var v = s.view
      let span = v.barModel.thumbSpan(w, MinThumbPx)
      if x >= float(span.start) and x < float(span.start + span.length):
        s.dragging = true
        s.grab = x - float(span.start)
        listenDoc("mousemove", onMove)
        listenDoc("mouseup", onUp)
      else:
        # §4.2: a press on the track centres the column under it.
        discard v.clickTrack(trackFractionAt(clamp(int(x), 0, w - 1), w))
        s.moveTo(v))
    container.listenWheel(proc(ev: JsObject) =
      let dx = ev.wheelDeltaXOf()
      let shiftedVertical = dx == 0.0 and ev.shiftKeyOf() and
                            ev.wheelDeltaYOf() != 0.0
      if shiftedVertical:
        # §4.3: Shift + vertical wheel is horizontal, never vertical. Consume
        # it even when horizontal movement clamps at either boundary.
        ev.stopEv()
        discard s.scrollByWheel(
          s.container.wheelPixels(ev, ev.wheelDeltaYOf()))
      elif dx != 0.0 and s.view.overflows:
        # Prefer the browser's real horizontal-wheel path. The next-frame
        # fallback covers Electron when that path consumes no delta.
        s.queueWheelFallback(s.container.wheelPixels(ev, dx)))
    container.listen("scroll", proc(ev: JsObject) = s.refresh())
    everyMs(proc() = s.refresh(), 250)
    s.refresh()
    s

  proc viewOperation*(container: JsObject; operation: string): bool =
    ## §4.4's `view.*` operations on a desktop output pane's scroll container
    ## — through the shared model, in pixels: `WheelColumns` of the pane's
    ## own monospaced column a step, half the view, or back to the start.
    ## Answers whether the view moved.
    var v = container.horizontalViewOf()
    let step = int(round(float(WheelColumns) * container.columnPxOf()))
    let moved =
      case operation
      of "view.scroll-left": v.scrollBy(-step)
      of "view.scroll-right": v.scrollBy(step)
      of "view.scroll-left-half": v.scrollHalf(right = false)
      of "view.scroll-right-half": v.scrollHalf(right = true)
      of "view.scroll-to-line-start": v.scrollToLineStart()
      else: false
    if moved:
      container.setScrollLeft(float(v.leftCol))
    moved
