## views/table_fit_dom.nim — PLAT-70 Part I on the desktop (Electron and the
## web build): the table panes fit or scroll (Horizontal-Overflow.md §5.5).
##
## The decision is the shared solver's (`viewmodels/table_fit`), reached
## through the projection every front-end shares (`views/table_fit_plan`):
## this module measures what only a browser knows — a pane's width and one
## character of its font — and writes the plan onto the DOM. A native
## renderer measures its own layout instead (`views/table_fit_native`):
##
##   * the Event Log: its viewport in characters, reported to the ViewModel
##     (`EventLogVM.setTableMetrics`), which lays the columns out in the
##     terminal's units (`isonim_event_log_view.desktopFit`); in SCROLL the
##     header strip follows the body's sideways scroll;
##   * the Call Trace: each drawn row's floor (its text's left, its callee's
##     name, a `…`) and whole width, measured off the row; every row is cut
##     at the pane's right edge (its call box a table cell, `data-ct-cell`,
##     so Part B's pass marks the cut and gives it the hover, the detail and
##     the copy). D-123 (Nikolay, 2026-12-26; amends §5.5.5 — OQ-H5): when a
##     row is cut, the list ALSO scrolls sideways, laid out as wide as its
##     widest whole row (up to `CallRevealMaxCells` characters), and the
##     cut follows the pane's right edge as it scrolls (`revealBoxes`), so
##     scrolling right reveals the rest;
##   * the State pane: each row's floor (everything but its value, and the
##     value's first cells) measured off the row; in SCROLL the rows are as
##     wide as the widest floor and the box scrolls sideways.
##
## `data-ct-fit` on each pane's scroller says the mode (`fit`, `shrink`,
## `scroll`), for a reader of the DOM.

when defined(js):
  import std/[jsffi, math]
  from std/unicode import runeLen
  from isonim/core/owner import onCleanup

  import ./table_fit_plan
  from ./value_cut import floorCells, ValueWholeUpTo

  export TableFitAttribute, CalleeAttribute

  proc charPxOf(el: JsObject): float {.importjs: """(function(el){
      const s = getComputedStyle(el);
      const key = s.fontStyle + ' ' + s.fontWeight + ' ' + s.fontSize + ' ' + s.fontFamily;
      const cache = (window.__ctCharPxCache = window.__ctCharPxCache || {});
      if (cache[key] !== undefined) return cache[key];
      const c = (window.__ctCharCanvas = window.__ctCharCanvas ||
                 document.createElement('canvas')).getContext('2d');
      if (!c) return 8;
      c.font = key;
      const w = c.measureText('0000000000').width / 10;
      const res = w > 0 ? w : 8;
      cache[key] = res;
      return res;
    })(#)""".}
  proc isConnectedJs(el: JsObject): bool {.importjs: "(function(e){return !!(e && e.isConnected);})(#)".}
  proc disconnectObs(o: JsObject) {.importjs: "(function(o){if(o)o.disconnect();})(#)".}
  proc getStyleProp(el: JsObject; key: cstring): cstring {.importjs: "(#.style.getPropertyValue(#) || '')".}
  proc clientWidthOf(el: JsObject): float {.importjs: "#.clientWidth".}
  proc queryAll(el: JsObject; sel: cstring): seq[JsObject]
    {.importjs: "Array.from(#.querySelectorAll(#))".}
  proc query(el: JsObject; sel: cstring): JsObject
    {.importjs: "#.querySelector(#)".}
  proc isNil(el: JsObject): bool {.importjs: "(# == null)".}
  proc attr(el: JsObject; name: cstring): cstring
    {.importjs: "(#.getAttribute(#) || '')".}
  proc setAttr(el: JsObject; name, value: cstring)
    {.importjs: "(function(e,n,v){if(e.getAttribute(n)!==v)e.setAttribute(n,v);})(#,#,#)".}
    ## Writes only a CHANGED mode: the pass runs on every repaint, and an
    ## unchanged mode written again is a DOM mutation that changes nothing.
  proc setStyle(el: JsObject; key, value: cstring)
    {.importjs: "#.style.setProperty(#, #)".}
  proc removeStyle(el: JsObject; key: cstring)
    {.importjs: "#.style.removeProperty(#)".}
  proc textOf(el: JsObject): cstring {.importjs: "(#.textContent || '')".}
  proc leftIn(el, row: JsObject): float {.importjs: """(function(el,row){
      return el.getBoundingClientRect().left - row.getBoundingClientRect().left;
    })(#,#)""".}
  proc scrollLeftOf(el: JsObject): float {.importjs: "#.scrollLeft".}
  proc setScrollLeft(el: JsObject; v: float) {.importjs: "#.scrollLeft = #".}
  proc listen(el: JsObject; name: cstring; f: proc(ev: JsObject))
    {.importjs: "#.addEventListener(#, #, {passive: true})".}
  proc newResizeObserver(f: proc()): JsObject
    {.importjs: "new ResizeObserver(#)".}
  proc observeSize(o, el: JsObject) {.importjs: "#.observe(#)".}
  proc newMutationObserver(f: proc()): JsObject
    {.importjs: "new MutationObserver(#)".}
  proc observeTree(o, el: JsObject)
    {.importjs: "#.observe(#, {childList: true, subtree: true, characterData: true})".}
  proc rafJs(f: proc()) {.importjs: "requestAnimationFrame(#)".}
  proc setTimeoutJs(f: proc(); ms: int): int {.importjs: "setTimeout(#, #)".}
  proc clearTimeoutJs(id: int) {.importjs: "clearTimeout(#)".}
  proc fixedAroundPx(cell: JsObject): float {.importjs: """(function(cell){
      // A value cell's row less the value: from the row's left to the cell,
      // and from the cell to the right of its last drawn sibling (the type,
      // the controls) — not the row's blank right part.
      const host = cell.closest('[data-variable-name]') || cell.parentElement;
      const hr = host.getBoundingClientRect();
      const cr = cell.getBoundingClientRect();
      let right = cr.right;
      for (const sib of cell.parentElement.children) {
        if (sib === cell) continue;
        if (getComputedStyle(sib).position === 'absolute') continue;
        const r = sib.getBoundingClientRect();
        if (r.width > 0) right = Math.max(right, r.right);
      }
      return (cr.left - hr.left) + (right - cr.right);
    })(#)""".}

  proc nameGivesPx(cell: JsObject): float {.importjs: """(function(cell){
      // D-120: what the row's name can still give up — its drawn width less
      // its floor (the `min-width` state.styl gives it from
      // `--st-name-floor`).  The fit counts the name at its floor, as the
      // row's CSS lays it out on a narrow pane.
      const host = cell.closest('[data-variable-name]');
      const name = host && host.querySelector('.value-name');
      if (!name) return 0;
      const floor = parseFloat(getComputedStyle(name).minWidth) || 0;
      return Math.max(0, name.getBoundingClientRect().width - floor);
    })(#)""".}

  proc applyMode(scroller, inner: JsObject; fit: TableFit; widthPx: int) =
    ## The scroller's sideways scroll exists only in SCROLL (§4.1's
    ## overflow-only bar); out of it the view returns to its left edge.
    scroller.setAttr(TableFitAttribute, cstring($fit.mode))
    if fit.overflows:
      if scroller.getStyleProp("overflow-x") != cstring"auto":
        scroller.setStyle("overflow-x", "auto")
      let mw = cstring($widthPx & "px")
      if inner.getStyleProp("min-width") != mw:
        inner.setStyle("min-width", mw)
    else:
      if scroller.getStyleProp("overflow-x") != cstring"hidden":
        scroller.setStyle("overflow-x", "hidden")
      if inner.getStyleProp("min-width").len > 0:
        inner.removeStyle("min-width")
      if scroller.scrollLeftOf > 0.0: scroller.setScrollLeft(0.0)

  # -------------------------------------------------------------------------
  # The Event Log
  # -------------------------------------------------------------------------

  proc attachEventLogFit*(scrollBody, dataTable: JsObject;
                          report: proc(cells: int; charPx: float)) =
    ## Report the columns' viewport, in characters of the table's font, on
    ## every resize; keep the header strip over the body's sideways scroll.
    let measure = proc() =
      if not scrollBody.isConnectedJs: return
      let px = max(1.0, dataTable.charPxOf)
      report(int(floor((scrollBody.clientWidthOf - float(ScrubberPx)) / px)),
             px)
    # The header strip sits above the scrolling body: it follows the body's
    # sideways scroll by a translation (the table clips it in SCROLL,
    # `components/table_overflow.styl`), so each title stays over its cells.
    let follow = proc() =
      if not scrollBody.isConnectedJs: return
      let head = dataTable.query(".eventLog-column-header")
      if not head.isNil:
        let left = scrollBody.scrollLeftOf
        if left > 0.0:
          head.setStyle("transform", cstring("translateX(" & $(-left) & "px)"))
        else:
          head.removeStyle("transform")
    let ro = newResizeObserver(proc() =
      measure()
      follow())
    ro.observeSize(scrollBody)
    onCleanup proc() = disconnectObs(ro)
    measure()
    scrollBody.listen("scroll", proc(ev: JsObject) = follow())

  # -------------------------------------------------------------------------
  # The Call Trace
  # -------------------------------------------------------------------------

  proc setEdge(box: JsObject; edgePx: int) {.importjs: "#.__ctEdgePx = #".}
  proc revealBoxes(lines: JsObject; x: int) {.importjs: """(function(lines, x){
      // D-123: each drawn call box ends at the pane's right edge wherever the
      // list is scrolled to: its edge with the list at the left, plus the
      // sideways scroll. Written on the boxes themselves (about one per row
      // on screen), not as a custom property on the list, which would make
      // the browser restyle every element under it on every frame.
      for (const box of lines.querySelectorAll('.call-child-box')) {
        const edge = box.__ctEdgePx;
        if (edge === undefined) continue;
        const mw = (edge + x) + 'px';
        if (box.style.maxWidth !== mw) box.style.maxWidth = mw;
      }
    })(#, #)""".}

  proc fitCallTrace*(scroller, lines: JsObject): TableFit =
    ## §5.5.3 / §5.5.5 over the drawn rows: measured here, decided and
    ## projected by `table_fit_plan.planCallTraceFit`; D-123's reveal.
    let rows = lines.queryAll(".calltrace-call-line")
    if rows.len == 0:
      return
    var geometry: seq[CallRowGeometry]
    var boxes: seq[JsObject]
    for row in rows:
      let box = row.query(".call-child-box")
      let text = row.query(".call-text")
      if box.isNil or text.isNil:
        continue
      geometry.add CallRowGeometry(
        textLeftPx: text.leftIn(row), boxLeftPx: box.leftIn(row),
        charPx: text.charPxOf,
        calleeRunes: ($box.attr(CalleeAttribute)).runeLen,
        wholeRunes: ($box.attr(CallFullTextAttribute)).runeLen)
      boxes.add box
    let plan = planCallTraceFit(geometry, scroller.clientWidthOf)
    result = plan.fit
    for i, box in boxes:
      # Each row's call box ends at the pane's right edge, plus the list's
      # sideways scroll (D-123, `revealBoxes` below): past it the text is cut
      # (Part B's pass marks it, `components/table_overflow.styl` draws `…`).
      box.setStyle("min-width", "0")
      box.setEdge(plan.edgeMaxWidthPx[i])
      box.setStyle("overflow", "hidden")
    scroller.setAttr(TableFitAttribute, cstring($result.mode))
    if plan.scrolls:
      if scroller.getStyleProp("overflow-x") != cstring"auto":
        scroller.setStyle("overflow-x", "auto")
      let mw = cstring($plan.revealPx & "px")
      if lines.getStyleProp("min-width") != mw:
        lines.setStyle("min-width", mw)
    else:
      if scroller.getStyleProp("overflow-x") != cstring"hidden":
        scroller.setStyle("overflow-x", "hidden")
      if lines.getStyleProp("min-width").len > 0:
        lines.removeStyle("min-width")
      if scroller.scrollLeftOf > 0.0: scroller.setScrollLeft(0.0)
    # The browser may have clamped the scroll to a narrower list: the cut
    # follows where the list really is.
    revealBoxes(lines, int(round(scroller.scrollLeftOf)))

  proc attachCallTraceFit*(scroller, lines: JsObject;
                           onFitted: proc() = nil;
                           onRevealed: proc() = nil) =
    ## Fit the call rows after every change of the rows and every resize.
    ## Invokes `onFitted` after setting row `max-width` constraints so table
    ## overflow passes (`table_overflow_dom`) can re-measure truncated cells,
    ## and `onRevealed` (else `onFitted`) once a sideways scroll rests
    ## (D-123): the rows it revealed are no longer cut.
    var scheduled = false
    let run = proc() =
      if scheduled or not scroller.isConnectedJs: return
      scheduled = true
      rafJs(proc() =
        scheduled = false
        if not scroller.isConnectedJs: return
        discard fitCallTrace(scroller, lines)
        if not onFitted.isNil:
          onFitted())
    let ro = newResizeObserver(run)
    ro.observeSize(scroller)
    let mo = newMutationObserver(run)
    mo.observeTree(lines)
    onCleanup proc() =
      disconnectObs(ro)
      disconnectObs(mo)
    # D-123: THE CUT FOLLOWS THE SIDEWAYS SCROLL. Light on purpose: a scroll
    # that does not move the list sideways (the vertical one, every wheel
    # tick) costs one read; a sideways one writes the drawn boxes' widths
    # once a frame, and the cut marks (`…`, hover) are re-read once the list
    # rests.
    var lastX = 0.0
    var revealQueued = false
    var settleTimer = 0
    let revealed = if onRevealed.isNil: onFitted else: onRevealed
    let settle = proc() =
      settleTimer = 0
      if scroller.isConnectedJs and not revealed.isNil:
        revealed()
    scroller.listen("scroll", proc(ev: JsObject) =
      if revealQueued: return
      let x = scroller.scrollLeftOf
      if x == lastX: return
      revealQueued = true
      rafJs(proc() =
        revealQueued = false
        if not scroller.isConnectedJs: return
        lastX = scroller.scrollLeftOf
        revealBoxes(lines, int(round(lastX)))
        if settleTimer != 0: clearTimeoutJs(settleTimer)
        settleTimer = setTimeoutJs(settle, 120)))
    run()

  # -------------------------------------------------------------------------
  # The State pane
  # -------------------------------------------------------------------------

  proc fitState*(container, rowContainer: JsObject): TableFit =
    ## §5.5.3: each value row's floor is what is not its value — the
    ## indent, the name, the controls — and the value's first cells
    ## (`table_fit_plan.planStateFit`).  D-120: the name and the value
    ## counted at the floors the row's CSS cuts them to (the name to about
    ## three characters and "…", the value likewise), so the pane scrolls
    ## sideways only when even the cut rows do not fit.
    var geometry: seq[StateRowGeometry]
    for cell in rowContainer.queryAll("[data-ct-cell]"):
      let text = $cell.textOf
      geometry.add StateRowGeometry(fixedPx: cell.fixedAroundPx - cell.nameGivesPx,
                                    charPx: cell.charPxOf,
                                    valueRunes: text.runeLen,
                                    valueFloorCells: floorCells(text, ValueWholeUpTo))
    result = planStateFit(geometry, container.clientWidthOf)
    applyMode(container, rowContainer, result, result.compositeWidth)

  proc attachStateFit*(container, rowContainer: JsObject) =
    var scheduled = false
    let run = proc() =
      if scheduled or not container.isConnectedJs: return
      scheduled = true
      rafJs(proc() =
        scheduled = false
        if not container.isConnectedJs: return
        discard fitState(container, rowContainer))
    let ro = newResizeObserver(run)
    ro.observeSize(container)
    let mo = newMutationObserver(run)
    mo.observeTree(rowContainer)
    onCleanup proc() =
      disconnectObs(ro)
      disconnectObs(mo)
    run()
