## views/isonim_flow_display_modes_view.nim
##
## Interactive IsoNim Web view for ALL four Omniscience / Flow display modes:
##   1. Parallel Columns Overlay + Expression Legends (`fdmParallel`)
##   2. Multiline Between-Lines Expression-Aligned Visualization (`fdmMultiline`)
##   3. True Token-Level Inline Inlays + Eye-Icon Full Popover (`fdmInline`)
##   4. Focus-Driven Zoomable Loop-Iteration Timeline (`fdmLoopTimeline`)
##
## Every placement, column width, collision resolution, tier classification,
## and pixel-hover hit-test delegates directly to the pure renderer-free
## ViewModel functions in `viewmodels/flow_layout.nim`.

when not defined(js):
  {.error: "isonim_flow_display_modes_view.nim requires the JS backend (nim js)".}

import std/[math, strutils]

import isonim/core/[computation, owner, signals]
import isonim/web/dom_api as isonim_dom

import ../viewmodels/flow_layout
import ../../stories/flow_display_modes_stories

# ---------------------------------------------------------------------------
# Minimal JS helpers for pointer geometry & input value reading
# ---------------------------------------------------------------------------

proc evClientX(ev: isonim_dom.Event): float {.importjs: "(Number((#).clientX) || 0)".}
proc evClientY(ev: isonim_dom.Event): float {.importjs: "(Number((#).clientY) || 0)".}
proc evInputFloat(ev: isonim_dom.Event): float {.importjs: "(parseFloat((#).target.value) || 1.0)".}
proc elRectLeft(el: isonim_dom.Element): float {.importjs: "(#.getBoundingClientRect().left)".}
proc elRectTop(el: isonim_dom.Element): float {.importjs: "(#.getBoundingClientRect().top)".}
proc elRectBottom(el: isonim_dom.Element): float {.importjs: "(#.getBoundingClientRect().bottom)".}
proc elRectWidth(el: isonim_dom.Element): float {.importjs: "(#.getBoundingClientRect().width)".}
proc elRectHeight(el: isonim_dom.Element): float {.importjs: "(#.getBoundingClientRect().height)".}
proc elClientWidth(el: isonim_dom.Element): float {.importjs: "(Number((#).clientWidth) || 0)".}
proc elScrollLeft(el: isonim_dom.Element): float {.importjs: "(Number((#).scrollLeft) || 0)".}
proc setInputRangeValue(el: isonim_dom.Element; v: cstring) {.importjs: "((#).value = #)".}

proc mkEl(tag, className: string): isonim_dom.Element =
  result = isonim_dom.createElement(isonim_dom.document, cstring(tag))
  if className.len > 0:
    isonim_dom.setAttribute(result, cstring"class", cstring(className))

proc addChild(parent, child: isonim_dom.Element) =
  discard isonim_dom.appendChild(isonim_dom.Node(parent), isonim_dom.Node(child))

proc addText(parent: isonim_dom.Element; s: string) =
  discard isonim_dom.appendChild(isonim_dom.Node(parent),
    isonim_dom.createTextNode(isonim_dom.document, cstring(s)))

proc setAttr(el: isonim_dom.Element; k, v: string) =
  isonim_dom.setAttribute(el, cstring(k), cstring(v))

proc setCss(el: isonim_dom.Element; k, v: string) =
  isonim_dom.setStyleProperty(el, cstring(k), cstring(v))

proc onEv(el: isonim_dom.Element; evName: string; cb: proc(ev: isonim_dom.Event)) =
  isonim_dom.addEventListener(isonim_dom.Node(el), cstring(evName), cb)

# Dedicated closure-factory procs so closures created inside `for` loops never
# share a single Nim-JS loop-frame environment across iterations.
proc bindEyeClick(btn: isonim_dom.Element; name, fullVal: string;
                  onOpen: proc(n, f: string; x, y: float)) =
  onEv(btn, "click", proc(ev: isonim_dom.Event) =
    let ax = elRectLeft(btn)
    let ay = elRectTop(btn) + 18.0
    onOpen(name, fullVal, ax, ay))

proc bindIntClick(btn: isonim_dom.Element; value: int; onSelect: proc(v: int)) =
  onEv(btn, "click", proc(ev: isonim_dom.Event) = onSelect(value))

proc bindModeClick(btn: isonim_dom.Element; mode: FlowDisplayMode;
                   onSelect: proc(m: FlowDisplayMode)) =
  onEv(btn, "click", proc(ev: isonim_dom.Event) = onSelect(mode))

proc bindFilterClick(btn: isonim_dom.Element; filter: FlowValueDisplayFilter;
                     onSelect: proc(f: FlowValueDisplayFilter)) =
  onEv(btn, "click", proc(ev: isonim_dom.Event) = onSelect(filter))

proc bindTimelineLaneEvents(
    lane, cursor: isonim_dom.Element;
    loopId, trackIndex: int;
    onMove: proc(laneEl, cursorEl: isonim_dom.Element; lid, tidx: int; clientX: float);
    onLeave: proc(cursorEl: isonim_dom.Element);
    onClick: proc(laneEl: isonim_dom.Element; lid: int; clientX: float)) =
  onEv(lane, "mousemove", proc(ev: isonim_dom.Event) =
    onMove(lane, cursor, loopId, trackIndex, evClientX(ev)))
  onEv(lane, "mouseleave", proc(ev: isonim_dom.Event) =
    onLeave(cursor))
  onEv(lane, "click", proc(ev: isonim_dom.Event) =
    onClick(lane, loopId, evClientX(ev)))

# ---------------------------------------------------------------------------
# Lightweight Noir/Rust syntax highlighter for crisp readable code lines
# ---------------------------------------------------------------------------

const
  CodeKeywords = [
    "pub", "fn", "let", "mut", "for", "in", "if", "else", "return", "true", "false"
  ]
  CodeTypes = ["u64", "Field", "bool", "Note"]

proc appendHighlightedCode(parent: isonim_dom.Element; text: string) =
  ## Append syntax-colored spans for `text` without altering character columns.
  if text.len == 0:
    return
  let commentAt = text.find("//")
  let codePart = if commentAt >= 0: text[0 ..< commentAt] else: text
  var i = 0
  while i < codePart.len:
    let ch = codePart[i]
    if ch in {'a'..'z', 'A'..'Z', '_'}:
      var j = i + 1
      while j < codePart.len and codePart[j] in {'a'..'z', 'A'..'Z', '0'..'9', '_'}:
        inc j
      let word = codePart[i ..< j]
      var cls = ""
      if word in CodeKeywords:
        cls = "ct-tok-kw"
      elif word in CodeTypes:
        cls = "ct-tok-type"
      elif j < codePart.len and codePart[j] == '(':
        cls = "ct-tok-fn"
      if cls.len > 0:
        let sp = mkEl("span", cls)
        addText(sp, word)
        addChild(parent, sp)
      else:
        addText(parent, word)
      i = j
    elif ch in {'0'..'9'}:
      var j = i + 1
      while j < codePart.len and codePart[j] in {'0'..'9', 'x', 'a'..'f', 'A'..'F', '_'}:
        inc j
      let sp = mkEl("span", "ct-tok-num")
      addText(sp, codePart[i ..< j])
      addChild(parent, sp)
      i = j
    else:
      var j = i + 1
      while j < codePart.len and codePart[j] notin {'a'..'z', 'A'..'Z', '_', '0'..'9'}:
        inc j
      addText(parent, codePart[i ..< j])
      i = j
  if commentAt >= 0:
    let sp = mkEl("span", "ct-tok-cmt")
    addText(sp, text[commentAt .. ^1])
    addChild(parent, sp)

# ---------------------------------------------------------------------------
# Formatting helpers
# ---------------------------------------------------------------------------

proc modeName(m: FlowDisplayMode): string =
  case m
  of fdmParallel: "Parallel Columns"
  of fdmMultiline: "Multiline"
  of fdmInline: "Inline"
  of fdmLoopTimeline: "Loop Timeline"

proc modeKey(m: FlowDisplayMode): string =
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

proc filterKey(f: FlowValueDisplayFilter): string =
  case f
  of fvdfBefore: "before"
  of fvdfAfter: "after"
  of fvdfBeforeAndAfter: "both"

proc tierLabel(t: TimelineTier): string =
  case t
  of ttValues: "Values"
  of ttShrinked: "Shrinked"
  of ttContinuous: "Continuous"

proc tierCss(t: TimelineTier): string =
  case t
  of ttValues: "tier-values"
  of ttShrinked: "tier-shrinked"
  of ttContinuous: "tier-continuous"

proc branchCss(b: TimelineBranchState): string =
  case b
  of tbsNeutral: "branch-neutral"
  of tbsTaken: "branch-taken"
  of tbsNotTaken: "branch-not-taken"
  of tbsWarning: "branch-warning"

proc branchLabel(b: TimelineBranchState): string =
  case b
  of tbsNeutral: "neutral"
  of tbsTaken: "taken"
  of tbsNotTaken: "skipped"
  of tbsWarning: "flagged"

proc fmtPx1(v: float): string =
  let rounded = round(v * 10.0) / 10.0
  let whole = int(rounded)
  let frac = int(round(abs(rounded - float(whole)) * 10.0))
  if frac == 0: $whole else: $whole & "." & $frac

proc renderFormattedValueSpans(parent: isonim_dom.Element;
                               beforeText, afterText, displayText: string;
                               mode: FlowValueMode) =
  if mode == fvmBeforeAndAfter and beforeText.len > 0 and afterText.len > 0:
    let b = mkEl("span", "ct-flow-val-before")
    addText(b, beforeText)
    addChild(parent, b)
    let arr = mkEl("span", "ct-flow-val-arrow")
    addText(arr, "→")
    addChild(parent, arr)
    let a = mkEl("span", "ct-flow-val-after")
    addText(a, afterText)
    addChild(parent, a)
  elif mode == fvmAfter and displayText.startsWith("→"):
    let arr = mkEl("span", "ct-flow-val-arrow")
    addText(arr, "→")
    addChild(parent, arr)
    let a = mkEl("span", "ct-flow-val-after")
    addText(a, displayText["→".len .. ^1])
    addChild(parent, a)
  else:
    addText(parent, displayText)

# ---------------------------------------------------------------------------
# Mode 1: Parallel Columns Overlay + Legends
# ---------------------------------------------------------------------------

proc renderParallelMode(host: isonim_dom.Element;
                        scenario: FlowDisplayScenario;
                        filter: FlowValueDisplayFilter) =
  var inputs: seq[FlowParallelLineInput] = @[]
  for ln in scenario.lines:
    inputs.add(FlowParallelLineInput(
      line: ln.line, sourceText: ln.text, values: ln.values))
  let grid = computeParallelColumnGrid(inputs, tabSize = 4, filter = filter,
                                       maxValueChars = 10)

  let table = mkEl("table", "ct-flow-parallel-table")
  setAttr(table, "data-flow-mode", "parallel")

  let thead = mkEl("thead", "ct-flow-parallel-head")
  let hdrRow = mkEl("tr", "")
  let codeTh = mkEl("th", "ct-flow-parallel-head-cell is-code-col")
  addText(codeTh, "Source (" & scenario.path & ")")
  addChild(hdrRow, codeTh)
  for col in grid.legend:
    let th = mkEl("th", "ct-flow-parallel-head-cell is-legend-col")
    setAttr(th, "data-legend-col", col.name)
    addText(th, col.name)
    addChild(hdrRow, th)
  addChild(thead, hdrRow)
  addChild(table, thead)

  let tbody = mkEl("tbody", "")
  for i, ln in scenario.lines:
    let rowPlan = grid.rows[i]
    var trClass = "ct-flow-parallel-row"
    if ln.active: trClass.add(" is-active-line")
    if ln.dimmed: trClass.add(" is-dimmed-line")
    let tr = mkEl("tr", trClass)
    setAttr(tr, "data-line", $ln.line)
    setAttr(tr, "data-indent", $rowPlan.indentLevel)

    let codeTd = mkEl("td", "ct-flow-parallel-code-cell")
    let numSpan = mkEl("span", "ct-flow-line-num")
    addText(numSpan, $ln.line)
    addChild(codeTd, numSpan)
    for _ in 0 ..< rowPlan.indentLevel:
      let ind = mkEl("span", "ct-flow-indent-badge")
      addChild(codeTd, ind)
    appendHighlightedCode(codeTd, ln.text.strip(leading = true, trailing = false))
    addChild(tr, codeTd)

    for cell in rowPlan.cells:
      var tdCls = "ct-flow-parallel-val-cell"
      if not cell.present:
        tdCls.add(" is-empty")
      elif cell.changed:
        tdCls.add(" is-changed")
      let td = mkEl("td", tdCls)
      setAttr(td, "data-col", cell.name)
      if cell.present:
        let pill = mkEl("span",
          if cell.changed: "ct-flow-val-pill is-changed" else: "ct-flow-val-pill")
        renderFormattedValueSpans(pill, cell.beforeText, cell.afterText,
                                  cell.displayText, cell.mode)
        if cell.truncated:
          setAttr(pill, "title", cell.fullText)
        addChild(td, pill)
      else:
        addText(td, "·")
      addChild(tr, td)
    addChild(tbody, tr)

  addChild(table, tbody)
  addChild(host, table)

# ---------------------------------------------------------------------------
# Mode 2: Multiline Under-Variables Visualization
# ---------------------------------------------------------------------------

proc renderMultilineMode(host: isonim_dom.Element;
                         scenario: FlowDisplayScenario;
                         filter: FlowValueDisplayFilter) =
  const CharWidthPx = 8.2
  let list = mkEl("div", "ct-flow-multiline-list")
  setAttr(list, "data-flow-mode", "multiline")

  for ln in scenario.lines:
    let blk = mkEl("div", "ct-flow-multiline-block")
    var rowCls = "ct-flow-multiline-code-row"
    if ln.active: rowCls.add(" is-active-line")
    if ln.dimmed: rowCls.add(" is-dimmed-line")
    let codeRow = mkEl("div", rowCls)
    setAttr(codeRow, "data-line", $ln.line)

    let numSpan = mkEl("span", "ct-flow-line-num")
    addText(numSpan, $ln.line)
    addChild(codeRow, numSpan)

    let codeSpan = mkEl("span", "ct-flow-multiline-code-text")
    appendHighlightedCode(codeSpan, ln.text)
    addChild(codeRow, codeSpan)
    addChild(blk, codeRow)

    if ln.values.len > 0:
      let anns = computeMultilineAnnotations(
        ln.text, ln.values, charWidthPx = CharWidthPx, filter = filter,
        minGapPx = 10.0, pillPadPx = 22.0, maxValueChars = 22)
      if anns.len > 0:
        let zone = mkEl("div", "ct-flow-multiline-zone")
        setAttr(zone, "data-multiline-line", $ln.line)
        var maxRight = 400.0
        var jogRank = 0
        for ann in anns:
          let rightEdge = ann.pillX + ann.pillWidth + 16.0
          if rightEdge > maxRight: maxRight = rightEdge
          if ann.needsConnector:
            let stemX = ann.anchorX + 4.0
            let pillAttachX = ann.pillX + 10.0
            if abs(pillAttachX - stemX) > 2.0:
              # Stagger horizontal elbow lanes (3px, 6px, 9px) so adjacent
              # connectors never fuse into an ambiguous T-junction!
              let jogY = 3.0 + float(jogRank mod 3) * 3.0
              inc jogRank
              let stem = mkEl("div", "ct-flow-multiline-stem")
              setCss(stem, "left", fmtPx1(stemX) & "px")
              setCss(stem, "height", fmtPx1(jogY) & "px")
              addChild(zone, stem)
              let jogLeft = min(stemX, pillAttachX)
              let jogW = abs(pillAttachX - stemX)
              let jog = mkEl("div", "ct-flow-multiline-jog")
              setCss(jog, "left", fmtPx1(jogLeft) & "px")
              setCss(jog, "top", fmtPx1(jogY) & "px")
              setCss(jog, "width", fmtPx1(jogW) & "px")
              addChild(zone, jog)
              let drop = mkEl("div", "ct-flow-multiline-drop")
              setCss(drop, "left", fmtPx1(pillAttachX) & "px")
              setCss(drop, "top", fmtPx1(jogY) & "px")
              setCss(drop, "height", fmtPx1(12.0 - jogY) & "px")
              addChild(zone, drop)
            else:
              let stem = mkEl("div", "ct-flow-multiline-stem")
              setCss(stem, "left", fmtPx1(stemX) & "px")
              setCss(stem, "height", "12px")
              addChild(zone, stem)

          let pill = mkEl("div",
            if ann.changed: "ct-flow-multiline-pill is-changed"
            else: "ct-flow-multiline-pill")
          setCss(pill, "left", fmtPx1(ann.pillX) & "px")
          setAttr(pill, "data-var", ann.name)
          setAttr(pill, "data-target-col", $ann.targetCol)
          setAttr(pill, "data-pill-x", fmtPx1(ann.pillX))
          if ann.truncated:
            setAttr(pill, "title", ann.fullValue)
          let nameSp = mkEl("span", "ct-flow-multiline-pill-name")
          addText(nameSp, ann.name & ":")
          addChild(pill, nameSp)
          let valSp = mkEl("span", "ct-flow-multiline-pill-val")
          renderFormattedValueSpans(valSp, ann.beforeText, ann.afterText,
                                    ann.value, ann.mode)
          addChild(pill, valSp)
          addChild(zone, pill)
        setCss(zone, "minWidth", fmtPx1(maxRight) & "px")
        addChild(blk, zone)

    addChild(list, blk)
  addChild(host, list)

# ---------------------------------------------------------------------------
# Mode 3: True Token-Level Inline Inlays + Clickable Eye-Icon Popover
# ---------------------------------------------------------------------------

proc renderInlineMode(host: isonim_dom.Element;
                      scenario: FlowDisplayScenario;
                      filter: FlowValueDisplayFilter) =
  let list = mkEl("div", "ct-flow-inline-list")
  setAttr(list, "data-flow-mode", "inline")

  var activePopover: isonim_dom.Element = nil
  proc closePopover() =
    if not activePopover.isNil:
      let p = activePopover
      activePopover = nil
      {.emit: "if (`p`.parentNode) `p`.parentNode.removeChild(`p`);".}

  proc showFullValuePopover(name, fullVal: string; anchorX, anchorY: float) =
    closePopover()
    let pop = mkEl("div", "ct-flow-inline-popover")
    setAttr(pop, "data-inline-popover", name)
    let hostW = max(560.0, elClientWidth(host))
    let clampedLeft = clamp(anchorX - 120.0, 16.0, max(16.0, hostW - 440.0))
    setCss(pop, "left", fmtPx1(clampedLeft) & "px")
    setCss(pop, "top", fmtPx1(anchorY + 8.0) & "px")
    let hdr = mkEl("div", "ct-flow-inline-popover-hdr")
    let ttl = mkEl("span", "")
    addText(ttl, name & " (full value · " & $fullVal.len & " chars)")
    addChild(hdr, ttl)
    let closeBtn = mkEl("button", "ct-flow-inline-popover-close")
    setAttr(closeBtn, "type", "button")
    addText(closeBtn, "×")
    onEv(closeBtn, "click", proc(ev: isonim_dom.Event) = closePopover())
    addChild(hdr, closeBtn)
    addChild(pop, hdr)
    let body = mkEl("div", "")
    addText(body, fullVal)
    addChild(pop, body)
    addChild(list, pop)
    activePopover = pop

  for ln in scenario.lines:
    var rowCls = "ct-flow-inline-row"
    if ln.active: rowCls.add(" is-active-line")
    if ln.dimmed: rowCls.add(" is-dimmed-line")
    let row = mkEl("div", rowCls)
    setAttr(row, "data-line", $ln.line)

    let numSpan = mkEl("span", "ct-flow-line-num")
    addText(numSpan, $ln.line)
    addChild(row, numSpan)

    let wrap = mkEl("span", "ct-flow-inline-code-wrap")
    let inlays = computeInlineInlayPlacements(ln.text, ln.values, filter = filter)
    var cursor = 0
    for inlay in inlays:
      let cut = clamp(inlay.insertCol, cursor, ln.text.len)
      if cut > cursor:
        appendHighlightedCode(wrap, ln.text[cursor ..< cut])
      cursor = cut

      let chip = mkEl("span",
        if inlay.changed: "ct-flow-inline-chip is-changed"
        else: "ct-flow-inline-chip")
      setAttr(chip, "data-inline-var", inlay.name)
      setAttr(chip, "data-insert-col", $inlay.insertCol)
      if not inlay.foundInSource:
        let nSp = mkEl("span", "ct-flow-inline-chip-name")
        addText(nSp, inlay.name & ":")
        addChild(chip, nSp)
      else:
        let eq = mkEl("span", "ct-flow-inline-chip-name")
        addText(eq, "=")
        addChild(chip, eq)
      renderFormattedValueSpans(chip, inlay.beforeText, inlay.afterText,
                                inlay.displayText, inlay.mode)
      if inlay.truncated:
        let eyeBtn = mkEl("button", "ct-flow-inline-eye-btn")
        setAttr(eyeBtn, "type", "button")
        setAttr(eyeBtn, "title", "Show full value of " & inlay.name)
        setAttr(eyeBtn, "data-eye-var", inlay.name)
        addText(eyeBtn, "◉")
        bindEyeClick(eyeBtn, inlay.name, inlay.fullText, showFullValuePopover)
        addChild(chip, eyeBtn)
      addChild(wrap, chip)

    if cursor < ln.text.len:
      appendHighlightedCode(wrap, ln.text[cursor .. ^1])

    addChild(row, wrap)
    addChild(list, row)

  addChild(host, list)

# ---------------------------------------------------------------------------
# Mode 4: Focus-Driven Zoomable Loop-Iteration Timeline
# ---------------------------------------------------------------------------

proc renderZoomableTimelineView*(host: isonim_dom.Element;
                                 scenario: FlowTimelineScenario;
                                 initialFocusedLoopId: int = -1;
                                 initialZoom: float = -1.0;
                                 initialHoverLoopId: int = -1;
                                 initialHoverIter: int = -1): proc() =
  ## Mount the interactive Focus-Driven Zoomable Loop-Iteration Timeline inside
  ## `host`. Returns a disposer for reactive signals.
  let startFocus =
    if initialFocusedLoopId > 0: initialFocusedLoopId
    else: scenario.defaultFocusedLoopId
  let startZoom =
    if initialZoom > 0.0: initialZoom
    else: scenario.defaultZoomScale

  var disposer: proc()
  createRoot proc(dispose: proc()) =
    disposer = dispose
    let focusedLoop = createSignal[int](startFocus)
    let zoomScale = createSignal[float](startZoom)
    var currentHover = TimelineHoverResult(hit: false, loopId: -1, iteration: -1)

    let shell = mkEl("div", "ct-flow-timeline-shell")
    setAttr(shell, "data-flow-mode", "timeline")
    addChild(host, shell)

    let controlsBar = mkEl("div", "ct-flow-timeline-controls")
    addChild(shell, controlsBar)

    let focusGroup = mkEl("div", "ct-flow-timeline-focus-group")
    addChild(controlsBar, focusGroup)

    let zoomGroup = mkEl("div", "ct-flow-timeline-zoom-group")
    let zoomOutBtn = mkEl("button", "ct-flow-zoom-btn")
    setAttr(zoomOutBtn, "type", "button")
    setAttr(zoomOutBtn, "data-timeline-zoom", "out")
    setAttr(zoomOutBtn, "title", "Zoom out")
    addText(zoomOutBtn, "−")
    onEv(zoomOutBtn, "click", proc(ev: isonim_dom.Event) =
      zoomScale.val = clamp(round(zoomScale.val * 0.72 * 100.0) / 100.0, 0.15, 6.0))
    addChild(zoomGroup, zoomOutBtn)

    let zoomSlider = mkEl("input", "ct-flow-zoom-slider")
    setAttr(zoomSlider, "type", "range")
    setAttr(zoomSlider, "min", "0.15")
    setAttr(zoomSlider, "max", "6.0")
    setAttr(zoomSlider, "step", "0.05")
    setAttr(zoomSlider, "data-timeline-zoom-slider", "true")
    setInputRangeValue(zoomSlider, cstring($startZoom))
    onEv(zoomSlider, "input", proc(ev: isonim_dom.Event) =
      zoomScale.val = clamp(evInputFloat(ev), 0.15, 6.0))
    addChild(zoomGroup, zoomSlider)

    let zoomInBtn = mkEl("button", "ct-flow-zoom-btn")
    setAttr(zoomInBtn, "type", "button")
    setAttr(zoomInBtn, "data-timeline-zoom", "in")
    setAttr(zoomInBtn, "title", "Zoom in")
    addText(zoomInBtn, "+")
    onEv(zoomInBtn, "click", proc(ev: isonim_dom.Event) =
      zoomScale.val = clamp(round(zoomScale.val * 1.38 * 100.0) / 100.0, 0.15, 6.0))
    addChild(zoomGroup, zoomInBtn)

    let zoomResetBtn = mkEl("button", "ct-flow-zoom-btn")
    setAttr(zoomResetBtn, "type", "button")
    setAttr(zoomResetBtn, "data-timeline-zoom", "reset")
    addText(zoomResetBtn, "1.0×")
    onEv(zoomResetBtn, "click", proc(ev: isonim_dom.Event) =
      zoomScale.val = 1.0)
    addChild(zoomGroup, zoomResetBtn)

    let zoomReadout = mkEl("span", "ct-flow-zoom-readout")
    setAttr(zoomReadout, "data-timeline-zoom-readout", "true")
    addChild(zoomGroup, zoomReadout)
    addChild(controlsBar, zoomGroup)

    let body = mkEl("div", "ct-flow-timeline-body")
    addChild(shell, body)

    let stageWrap = mkEl("div", "ct-flow-timeline-stage-wrap")
    addChild(body, stageWrap)

    let axisNote = mkEl("div", "ct-flow-timeline-axis-note")
    addChild(stageWrap, axisNote)

    let tracksHost = mkEl("div", "ct-flow-timeline-tracks")
    addChild(stageWrap, tracksHost)

    let codePane = mkEl("div", "ct-flow-timeline-code-pane")
    addChild(body, codePane)

    # Mounted directly on `shell` (above `stageWrap`'s horizontal scroll box)
    # so the pixel-hover tooltip floats freely with ZERO bottom-edge clipping!
    let popoverHost = mkEl("div", "ct-flow-timeline-hover-popover")
    setAttr(popoverHost, "data-timeline-popover", "true")
    setCss(popoverHost, "display", "none")
    addChild(shell, popoverHost)

    # Track current computed layout for hover/code rendering.
    var currentLayout: ZoomableLoopTimelineLayout

    proc paintPopover(hr: TimelineHoverResult; laneEl: isonim_dom.Element) =
      if not hr.hit:
        setCss(popoverHost, "display", "none")
        setAttr(popoverHost, "data-hover-active", "false")
        return
      popoverHost.innerHTML = ""
      setCss(popoverHost, "display", "block")
      setAttr(popoverHost, "data-hover-active", "true")
      setAttr(popoverHost, "data-hover-loop", $hr.loopId)
      setAttr(popoverHost, "data-hover-iter", $hr.iteration)

      let hdr = mkEl("div", "ct-flow-timeline-hover-hdr")
      let leftT = mkEl("span", "")
      let batchPart =
        if hr.parentIteration >= 0: " · Batch #" & $hr.parentIteration
        else: ""
      addText(leftT, hr.loopLabel & " · Iter #" & $hr.iteration & batchPart)
      addChild(hdr, leftT)
      let tag = mkEl("span", "ct-flow-timeline-tier-tag " & tierCss(hr.tier))
      addText(tag, tierLabel(hr.tier) & " · " & fmtPx1(hr.columnWidthPx) & "px")
      addChild(hdr, tag)
      addChild(popoverHost, hdr)

      let rows = mkEl("div", "ct-flow-timeline-hover-rows")
      for v in hr.values:
        let r = mkEl("div", "ct-flow-timeline-hover-row")
        let n = mkEl("span", "ct-flow-val-before")
        addText(n, v.name)
        addChild(r, n)
        let valEl = mkEl("span", "ct-flow-val-after")
        if v.beforeText.len > 0 and v.afterText.len > 0 and v.beforeText != v.afterText:
          addText(valEl, v.beforeText & " → " & v.afterText)
        elif v.value.len > 0:
          addText(valEl, v.value)
        else:
          addText(valEl, v.afterText)
        addChild(r, valEl)
        addChild(rows, r)
      addChild(popoverHost, rows)

      let hint = mkEl("div", "ct-flow-timeline-hover-hint")
      addText(hint, "Line " & $hr.line & " · branch: " & branchLabel(hr.branchState) &
        " · click strip to focus loop")
      addChild(popoverHost, hint)

      # Position relative to `shell` right beneath the hovered lane (or flip
      # above if close to the bottom of `shell`), clamped inside `shell` bounds.
      let shellLeft = elRectLeft(shell)
      let shellTop = elRectTop(shell)
      let shellW = max(560.0, elRectWidth(shell))
      let shellH = max(360.0, elRectHeight(shell))
      let laneLeft = elRectLeft(laneEl)
      let laneBottom = elRectBottom(laneEl)
      let laneTop = elRectTop(laneEl)

      let popW = max(290.0, elRectWidth(popoverHost))
      let popH = max(140.0, elRectHeight(popoverHost))
      let anchorScreenX = laneLeft + hr.anchorXPx
      let rawLeft = anchorScreenX - shellLeft - popW * 0.5
      let clampedLeft = clamp(rawLeft, 12.0, max(12.0, shellW - popW - 12.0))
      var topY = (laneBottom - shellTop) + 8.0
      if topY + popH > shellH - 10.0:
        topY = max(10.0, (laneTop - shellTop) - popH - 8.0)
      setCss(popoverHost, "left", fmtPx1(clampedLeft) & "px")
      setCss(popoverHost, "top", fmtPx1(topY) & "px")

    proc paintCodePane(layout: ZoomableLoopTimelineLayout; hr: TimelineHoverResult) =
      codePane.innerHTML = ""
      var focusedRange = (first: -1, last: -1)
      for tr in layout.tracks:
        if tr.focused:
          focusedRange = (first: tr.firstLine, last: tr.lastLine)
          break
      for idx, src in scenario.sourceLines:
        let lnNum = idx + 1
        var cls = "ct-flow-timeline-code-line"
        if lnNum >= focusedRange.first and lnNum <= focusedRange.last:
          cls.add(" is-focused-loop")
        if hr.hit and hr.line == lnNum:
          cls.add(" is-hovered-line")
        let row = mkEl("div", cls)
        let leftPart = mkEl("span", "")
        let numSp = mkEl("span", "ct-flow-line-num")
        addText(numSp, $lnNum)
        addChild(leftPart, numSp)
        appendHighlightedCode(leftPart, src)
        addChild(row, leftPart)

        if hr.hit:
          var matched: seq[string] = @[]
          for v in hr.values:
            if v.line == lnNum:
              if v.beforeText.len > 0 and v.afterText.len > 0 and v.beforeText != v.afterText:
                matched.add(v.name & ": " & v.beforeText & "→" & v.afterText)
              elif v.value.len > 0:
                matched.add(v.name & "=" & v.value)
          if matched.len > 0:
            let pill = mkEl("span", "ct-flow-val-pill is-changed")
            addText(pill, "iter #" & $hr.iteration & " · " & matched.join("  "))
            addChild(row, pill)
        addChild(codePane, row)

    createEffect proc() =
      let fId = focusedLoop.val
      let z = zoomScale.val
      let measuredW = elClientWidth(stageWrap)
      let viewportPx =
        if measuredW > 420.0: max(540.0, measuredW - 224.0)
        else: 820.0

      setInputRangeValue(zoomSlider, cstring($z))
      let pct = int(round(z * 100.0))
      zoomReadout.innerHTML = ""
      addText(zoomReadout, $pct & "%")

      let layout = computeZoomableLoopTimeline(
        scenario.loops,
        focusedLoopId = fId,
        zoomScale = z,
        viewportWidthPx = viewportPx,
        minLegiblePx = 128.0,
        minShrinkPx = 16.0)
      currentLayout = layout

      # Rebuild Focus pills with live tier & px/iter badges.
      focusGroup.innerHTML = ""
      let fLbl = mkEl("span", "ct-flow-timeline-focus-label")
      addText(fLbl, "Focus loop:")
      addChild(focusGroup, fLbl)

      proc selectFocusLoop(targetId: int) =
        currentHover = TimelineHoverResult(hit: false, loopId: -1, iteration: -1)
        setCss(popoverHost, "display", "none")
        setAttr(popoverHost, "data-hover-active", "false")
        focusedLoop.val = targetId

      for tr in layout.tracks:
        let pill = mkEl("button",
          if tr.focused: "ct-flow-timeline-focus-pill is-focused"
          else: "ct-flow-timeline-focus-pill")
        setAttr(pill, "type", "button")
        setAttr(pill, "data-focus-loop", $tr.loopId)
        setAttr(pill, "data-loop-tier", tierLabel(tr.tier))
        setAttr(pill, "data-col-width", fmtPx1(tr.columnWidthPx))
        let roleHint =
          if tr.focused: "Focused"
          elif tr.stretched: "Stretched"
          else: "Compressed"
        addText(pill, tr.label & " (" & $tr.iterationCount & ")")
        let tag = mkEl("span", "ct-flow-timeline-tier-tag " & tierCss(tr.tier))
        addText(tag, tierLabel(tr.tier) & " · " & fmtPx1(tr.columnWidthPx) & "px · " & roleHint)
        addChild(pill, tag)
        bindIntClick(pill, tr.loopId, selectFocusLoop)
        addChild(focusGroup, pill)

      # Axis summary note.
      axisNote.innerHTML = ""
      let leftNote = mkEl("span", "")
      addText(leftNote, "Shared execution timeline · Total span: " &
        fmtPx1(layout.totalWidthPx) & "px · Hover any compressed pixel strip to inspect exact iteration values")
      addChild(axisNote, leftNote)
      let rightNote = mkEl("span", "")
      addText(rightNote, "Tiers: Values ≥128px · Shrinked 16–127px · Continuous <16px")
      addChild(axisNote, rightNote)

      # Render all tracks aligned to the single coherent timeline width.
      tracksHost.innerHTML = ""
      let laneWidthPx = max(layout.totalWidthPx + 16.0, viewportPx)

      for trIdx, tr in layout.tracks:
        let row = mkEl("div", "ct-flow-timeline-track-row")
        setAttr(row, "data-track-loop", $tr.loopId)
        setAttr(row, "data-track-tier", tierLabel(tr.tier))
        setAttr(row, "data-track-col-width", fmtPx1(tr.columnWidthPx))

        let metaBtn = mkEl("button",
          if tr.focused: "ct-flow-timeline-track-meta is-focused"
          else: "ct-flow-timeline-track-meta")
        setAttr(metaBtn, "type", "button")
        setAttr(metaBtn, "data-track-focus-btn", $tr.loopId)
        let indentPrefix = if tr.depth > 0: "↳ " else: ""
        let tTitle = mkEl("span", "ct-flow-timeline-track-title")
        addText(tTitle, indentPrefix & tr.label)
        addChild(metaBtn, tTitle)
        let tSub = mkEl("span", "ct-flow-timeline-track-sub")
        addText(tSub, "L" & $tr.firstLine & "–" & $tr.lastLine & " · " & $tr.iterationCount & " iters")
        let tTag = mkEl("span", "ct-flow-timeline-tier-tag " & tierCss(tr.tier))
        addText(tTag, tierLabel(tr.tier))
        addChild(tSub, tTag)
        addChild(metaBtn, tSub)
        bindIntClick(metaBtn, tr.loopId, selectFocusLoop)
        addChild(row, metaBtn)

        let lane = mkEl("div", "ct-flow-timeline-lane " & tierCss(tr.tier))
        setCss(lane, "width", fmtPx1(laneWidthPx) & "px")
        setAttr(lane, "data-timeline-lane", $tr.loopId)
        setAttr(lane, "data-lane-tier", tierLabel(tr.tier))
        setAttr(lane, "data-lane-start-x", fmtPx1(tr.xPx))
        setAttr(lane, "data-lane-width", fmtPx1(tr.totalWidthPx))

        let cursorEl = mkEl("div", "ct-flow-timeline-cursor")
        setCss(cursorEl, "display", "none")
        addChild(lane, cursorEl)

        for col in tr.columns:
          var colCls = "ct-flow-timeline-col " & tierCss(col.tier) & " " &
            branchCss(col.branchState)
          if tr.stretched:
            colCls.add(" is-stretched")
          let colEl = mkEl("div", colCls)
          setCss(colEl, "left", fmtPx1(col.xPx) & "px")
          let drawW =
            if col.tier == ttContinuous: max(col.widthPx, 1.0)
            else: col.widthPx
          setCss(colEl, "width", fmtPx1(drawW) & "px")
          setAttr(colEl, "data-loop-id", $col.loopId)
          setAttr(colEl, "data-iteration", $col.iteration)
          setAttr(colEl, "data-tier", tierLabel(col.tier))
          setAttr(colEl, "data-width-px", fmtPx1(col.widthPx))

          case col.tier
          of ttValues:
            let hdr = mkEl("div", "ct-flow-timeline-col-hdr")
            let iterLbl = mkEl("span", "")
            let hdrTxt =
              if tr.stretched:
                "Batch #" & $col.iteration & " (stretched · " & fmtPx1(col.widthPx) & "px)"
              elif col.parentIteration >= 0:
                "B" & $col.parentIteration & " · #" & $(col.iteration mod 16)
              else:
                "Iter #" & $col.iteration
            addText(iterLbl, hdrTxt)
            addChild(hdr, iterLbl)
            let dot = mkEl("span", "ct-flow-timeline-branch-dot " & branchCss(col.branchState))
            addChild(hdr, dot)
            addChild(colEl, hdr)

            let valsEl = mkEl("div", "ct-flow-timeline-col-vals")
            # Show up to 2 crisp value lines inside legible columns.
            var specVals: seq[TimelineIterValue] = @[]
            for sp in scenario.loops:
              if sp.loopId == col.loopId and col.iteration < sp.perIterationValues.len:
                specVals = sp.perIterationValues[col.iteration]
                break
            var shown = 0
            for v in specVals:
              if v.name in ["batch", "idx"] and specVals.len > 2:
                continue
              let lnDiv = mkEl("div", "")
              if v.beforeText.len > 0 and v.afterText.len > 0 and v.beforeText != v.afterText:
                addText(lnDiv, v.name & ": " & v.beforeText & "→" & v.afterText)
              else:
                addText(lnDiv, v.name & "=" & v.value)
              addChild(valsEl, lnDiv)
              inc shown
              if shown >= 2: break
            addChild(colEl, valsEl)

          of ttShrinked:
            let idxSp = mkEl("span", "ct-flow-timeline-shrink-idx")
            addText(idxSp, "#" & $col.iteration)
            addChild(colEl, idxSp)
            let dot = mkEl("span", "ct-flow-timeline-branch-dot " & branchCss(col.branchState))
            addChild(colEl, dot)

          of ttContinuous:
            # Subtle intensity shading on gapless pixel strip.
            setCss(colEl, "opacity", fmtPx1(0.55 + col.intensity * 0.45))

          addChild(lane, colEl)

        # Live pointer hit-testing via pure `resolveTimelineHover`.
        let layoutSnap = layout
        bindTimelineLaneEvents(
          lane, cursorEl, tr.loopId, trIdx,
          onMove = proc(laneEl, cursorNode: isonim_dom.Element; lid, tidx: int; clientX: float) =
            let localX = clientX - elRectLeft(laneEl)
            let hr = resolveTimelineHover(scenario.loops, layoutSnap, lid, localX)
            if hr.hit:
              setCss(cursorNode, "display", "block")
              setCss(cursorNode, "left", fmtPx1(hr.anchorXPx) & "px")
              currentHover = hr
              paintPopover(hr, laneEl)
              paintCodePane(layoutSnap, hr)
            else:
              setCss(cursorNode, "display", "none")
              setCss(popoverHost, "display", "none")
              setAttr(popoverHost, "data-hover-active", "false"),
          onLeave = proc(cursorNode: isonim_dom.Element) =
            setCss(cursorNode, "display", "none")
            setCss(popoverHost, "display", "none")
            setAttr(popoverHost, "data-hover-active", "false")
            currentHover = TimelineHoverResult(hit: false, loopId: -1, iteration: -1)
            paintCodePane(layoutSnap, currentHover),
          onClick = proc(laneEl: isonim_dom.Element; lid: int; clientX: float) =
            let localX = clientX - elRectLeft(laneEl)
            let hr = resolveTimelineHover(scenario.loops, layoutSnap, lid, localX)
            if hr.hit and focusedLoop.val != lid:
              selectFocusLoop(lid))

        addChild(row, lane)
        addChild(tracksHost, row)

      # Optional initial hover pin (e.g., for deterministic hover showcase/QA).
      if initialHoverLoopId > 0 and initialHoverIter >= 0:
        for trIdx, tr in layout.tracks:
          if tr.loopId == initialHoverLoopId and initialHoverIter < tr.columns.len:
            let c = tr.columns[initialHoverIter]
            let hr = resolveTimelineHover(scenario.loops, layout,
                                          tr.loopId, c.xPx + c.widthPx * 0.5)
            if hr.hit:
              currentHover = hr
              paintCodePane(layout, hr)
            break
      else:
        paintCodePane(layout, currentHover)

  return proc() =
    if disposer != nil:
      disposer()
    host.innerHTML = ""

# ---------------------------------------------------------------------------
# Unified Interactive Flow Display Modes Panel (All 4 Modes + Before/After)
# ---------------------------------------------------------------------------

proc mountFlowDisplayModesPanel*(container: isonim_dom.Element;
                                 initialMode: FlowDisplayMode;
                                 showModeTabs: bool = true;
                                 initialFilter: FlowValueDisplayFilter = fvdfBeforeAndAfter;
                                 timelineFocusedLoopId: int = 1;
                                 timelineZoomScale: float = 1.0): proc() =
  ## Mount the complete interactive Omniscience / Flow Display Modes panel
  ## into `container`. Supports switching live across all 4 display modes
  ## (`Parallel Columns`, `Multiline`, `Inline`, `Loop Timeline`) and across
  ## `Before` / `After` / `Before→After` value filters.
  let displayScenario = settlementDisplayScenario()
  let timelineScenario = batchVerifierTimelineScenario(
    focusedLoopId = timelineFocusedLoopId,
    zoomScale = timelineZoomScale)

  var rootDisposer: proc()
  var childTimelineDisposer: proc()

  createRoot proc(dispose: proc()) =
    rootDisposer = dispose
    let activeMode = createSignal[FlowDisplayMode](initialMode)
    let activeFilter = createSignal[FlowValueDisplayFilter](initialFilter)

    let root = mkEl("div", "ct-flow-modes-root")
    addChild(container, root)

    let toolbar = mkEl("div", "ct-flow-modes-toolbar")
    addChild(root, toolbar)

    let titleGrp = mkEl("div", "ct-flow-modes-title-group")
    let fileBadge = mkEl("span", "ct-flow-modes-file-badge")
    let subSpan = mkEl("span", "ct-flow-modes-subtitle")
    addChild(titleGrp, fileBadge)
    addChild(titleGrp, subSpan)
    addChild(toolbar, titleGrp)

    let controls = mkEl("div", "ct-flow-modes-controls")
    addChild(toolbar, controls)

    let modeTabsHost = mkEl("div", "ct-flow-segmented")
    setAttr(modeTabsHost, "data-flow-mode-tabs", "true")
    if showModeTabs:
      addChild(controls, modeTabsHost)

    let filterHost = mkEl("div", "ct-flow-segmented")
    setAttr(filterHost, "data-flow-value-filter", "true")
    addChild(controls, filterHost)

    let canvas = mkEl("div", "ct-flow-modes-canvas")
    addChild(root, canvas)

    createEffect proc() =
      let mode = activeMode.val
      let filter = activeFilter.val
      setAttr(root, "data-active-flow-mode", modeKey(mode))
      setAttr(root, "data-active-value-filter", filterKey(filter))

      fileBadge.innerHTML = ""
      subSpan.innerHTML = ""
      if mode == fdmLoopTimeline:
        addText(fileBadge, timelineScenario.path)
        addText(subSpan, timelineScenario.subtitle)
      else:
        addText(fileBadge, displayScenario.path)
        addText(subSpan, displayScenario.subtitle)

      if showModeTabs:
        modeTabsHost.innerHTML = ""
        for m in [fdmParallel, fdmMultiline, fdmInline, fdmLoopTimeline]:
          let btn = mkEl("button",
            if m == mode: "ct-flow-seg-btn is-active" else: "ct-flow-seg-btn")
          setAttr(btn, "type", "button")
          setAttr(btn, "data-mode-tab", modeKey(m))
          addText(btn, modeName(m))
          bindModeClick(btn, m, proc(targetMode: FlowDisplayMode) =
            activeMode.val = targetMode)
          addChild(modeTabsHost, btn)

      filterHost.innerHTML = ""
      if mode == fdmLoopTimeline:
        setCss(filterHost, "display", "none")
      else:
        setCss(filterHost, "display", "inline-flex")
        for f in [fvdfBefore, fvdfAfter, fvdfBeforeAndAfter]:
          let btn = mkEl("button",
            if f == filter: "ct-flow-seg-btn is-active" else: "ct-flow-seg-btn")
          setAttr(btn, "type", "button")
          setAttr(btn, "data-value-filter", filterKey(f))
          addText(btn, filterLabel(f))
          bindFilterClick(btn, f, proc(targetFilter: FlowValueDisplayFilter) =
            activeFilter.val = targetFilter)
          addChild(filterHost, btn)

      if childTimelineDisposer != nil:
        childTimelineDisposer()
        childTimelineDisposer = nil
      canvas.innerHTML = ""

      case mode
      of fdmParallel:
        renderParallelMode(canvas, displayScenario, filter)
      of fdmMultiline:
        renderMultilineMode(canvas, displayScenario, filter)
      of fdmInline:
        renderInlineMode(canvas, displayScenario, filter)
      of fdmLoopTimeline:
        childTimelineDisposer = renderZoomableTimelineView(
          canvas, timelineScenario,
          initialFocusedLoopId = timelineFocusedLoopId,
          initialZoom = timelineZoomScale)

  return proc() =
    if childTimelineDisposer != nil:
      childTimelineDisposer()
      childTimelineDisposer = nil
    if rootDisposer != nil:
      rootDisposer()
      rootDisposer = nil
    container.innerHTML = ""
