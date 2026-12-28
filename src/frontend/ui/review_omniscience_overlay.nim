## Shared 3-Mode Omniscience Overlay Renderer for LiveDiff (`Default`, `Inline`,
## `Timeline`).
##
## Uses the exact production Omniscience components (`buildProductionValueChip`,
## `computeInlineInlayPlacements`, `computeMultilineAnnotations`,
## `buildElbowTConnectorSvg`, `fdmSyncConnectorEndpoints`, and
## `attachOmniscienceContextMenu`) directly inside Monaco's inline diff editor,
## applying harmonious `.ct-omni-on-added` / `.ct-omni-on-removed` surfaces so
## inserted visualizations blend cleanly over green/red diff washes.

when not defined(js):
  {.error: "review_omniscience_overlay.nim requires the JS backend".}

import std/[dom, jsffi, math, sets, strformat, strutils, tables]
import isonim/web/web_renderer
import isonim/web/dom_api as isonim_dom
import ../lib/monaco_lib
from ../view_vocabulary/markdown_text import markdownText
import ../viewmodel/viewmodels/[diff_document, flow_layout, omniscience_options,
                                review_flow_overlay]
import ../viewmodel/views/isonim_flow_inline_view
import ./[flow_display_modes_editor, flow_loop_slider, flow_value_change_tracker,
          review_diff_editor, review_flow_adapter]

type
  ReviewOmniscienceSink* = object
    bandLeft*: proc(px: int)
    widget*: proc(widget: js)
    zone*: proc(zoneId: int)
    inlineDecos*: proc(decs: seq[JsObject])

const
  ReviewTimelineBoxH = 22
  ReviewTimelineStride = 25
  ReviewTimelineTopPad = 5
  ReviewTimelineBotPad = 5

proc roCreateEl(tag, cls: string): dom.Element =
  result = dom.document.createElement(cstring(tag))
  if cls.len > 0:
    result.setAttribute(cstring"class", cstring(cls))

proc roSetStyleJs(el: dom.Element; prop, val: cstring) {.importjs: "#.style[#] = #".}
proc roSetStyle(el: dom.Element; prop, val: string) =
  roSetStyleJs(el, cstring(prop), cstring(val))

proc roTextJs(el: dom.Element; txt: cstring) {.importjs: "#.textContent = #".}
proc roText(el: dom.Element; txt: string) =
  roTextJs(el, cstring(txt))
proc roStopMouseDown(el: dom.Node) {.importjs: """
  (function(el) {
    if (!el) return;
    el.addEventListener('mousedown', function(e) { e.stopPropagation(); });
  })(#)
""".}

proc roBindClick(el: dom.Element; cb: proc()) {.importjs: """
  (function(el, cb) {
    if (!el) return;
    el.addEventListener('click', function(e) {
      e.preventDefault();
      e.stopPropagation();
      cb();
    });
  })(#, #)
""".}

proc passClick(onSelect: proc(loopId, iter: int); loopId, iter: int): proc() =
  ## One pass cell's click. Made here, one call per cell, and not inline in the
  ## loop over the cells: a Nim closure made inside a loop shares that loop's
  ## variables, so every cell selected the LAST pass.
  result = proc() = onSelect(loopId, iter)

func reviewDiffSurfaceClass*(doc: DiffDocument; modelLine: int): string =
  if modelLine <= 0 or modelLine > doc.lines.len:
    return ""
  case doc.lines[modelLine - 1].kind
  of dlkAdded: "ct-omni-on-added"
  of dlkRemoved: "ct-omni-on-removed"
  of dlkContext, dlkHunkHeader: ""

func reviewEmbeddedHeaderSurfaceClass*(doc: DiffDocument;
                                       afterLineNumber, firstModelLine: int): string =
  ## A header ViewZone (function call selector or loop iteration bar) only
  ## inherits the green/red diff wash when it is directly embedded INSIDE a
  ## contiguous added/removed block (both the line above it and the line below
  ## it share that diff kind). When it sits at the boundary above a green hunk
  ## (below neutral context or deleted lines), it stays on the neutral editor
  ## surface.
  let aboveCls = reviewDiffSurfaceClass(doc, afterLineNumber)
  let belowCls = reviewDiffSurfaceClass(doc, firstModelLine)
  if aboveCls.len > 0 and aboveCls == belowCls: aboveCls
  else: ""

func chipToFlowExprValue(chip: ReviewValueChip): FlowExprValueInput =
  let raw = chip.text.strip()
  let arrowIdx = raw.find("=>")
  if arrowIdx >= 0:
    let bTxt = raw[0 ..< arrowIdx].strip()
    let aTxt = raw[arrowIdx + 2 .. ^1].strip()
    FlowExprValueInput(
      name: chip.name,
      beforeText: bTxt,
      afterText: aTxt,
      hasBefore: bTxt.len > 0,
      hasAfter: aTxt.len > 0,
      tooltip: chip.name & " = " & raw)
  else:
    let isAssign = chip.name == "return"
    FlowExprValueInput(
      name: chip.name,
      beforeText: if isAssign: "" else: raw,
      afterText: if isAssign: raw else: "",
      hasBefore: not isAssign,
      hasAfter: isAssign,
      tooltip: chip.name & " = " & raw)

func chipsToFlowExprValues(chips: seq[ReviewValueChip]): seq[FlowExprValueInput] =
  for c in chips:
    result.add(chipToFlowExprValue(c))

func filterExprMode(v: FlowExprValueInput; filter: FlowValueDisplayFilter):
    tuple[mode: FlowValueMode, text: string] =
  let mode =
    case filter
    of fvdfBefore:
      if v.hasBefore: fvmBefore else: fvmAfter
    of fvdfAfter:
      if v.hasAfter: fvmAfter else: fvmBefore
    of fvdfBeforeAndAfter:
      if v.hasBefore and v.hasAfter and v.beforeText != v.afterText: fvmBeforeAndAfter
      elif v.hasAfter: fvmAfter
      else: fvmBefore
  let text =
    case mode
    of fvmBefore: v.beforeText
    of fvmAfter: v.afterText
    of fvmBeforeAndAfter: v.beforeText & " => " & v.afterText
  (mode, text)

proc placeReviewOmniscience*(
    editor: MonacoEditor;
    doc: DiffDocument;
    annotations: seq[ReviewValueAnnotation];
    scope, fontSize: int;
    opts: OmniscienceEditorOptions;
    sink: ReviewOmniscienceSink;
    changedChips: HashSet[tuple[sourceLine: int, name: string]] =
      initHashSet[tuple[sourceLine: int, name: string]]();
    diffEditor: js = nil;
    rootEl: dom.Element = nil;
    onSelectLoopIter: proc(loopId, iter: int) = nil;
    changedChipDelays: Table[tuple[sourceLine: int, name: string], float] =
      initTable[tuple[sourceLine: int, name: string], float]()) =
  ## Renders LiveDiff Omniscience using the exact same production components
  ## across all 3 modes (`odmDefault`, `odmInline`, `odmTimeline`).
  if editor.isNil:
    return
  let hiddenLines = editor.udHiddenLineSet(diffEditor)
  var visible: seq[ReviewValueAnnotation] = @[]
  for ann in annotations:
    if ann.modelLine <= 0 or ann.modelLine > doc.lines.len: continue
    if ann.values.len == 0 and ann.columns.len == 0: continue
    if udIsLineHidden(hiddenLines, ann.modelLine): continue
    visible.add(ann)

  if not sink.inlineDecos.isNil:
    sink.inlineDecos(@[])

  if visible.len == 0:
    return

  var sourceLines: seq[string] = @[]
  for ln in doc.lines:
    sourceLines.add(ln.text)

  let cw = editor.reviewCharWidthPx(fontSize)
  let contentW = max(520.0, float(editor.udContentWidth()))
  var annModelLines: seq[int] = @[]
  for ann in visible:
    annModelLines.add(ann.modelLine)
  let maxCodePx = float(editor.udMaxLineOffset(annModelLines))

  case opts.displayMode
  of odmDefault:
    # Mode 1: Production Default Omniscience (`.ct-omni-value` chips beside each
    # annotated line, respecting After-Code vs Aligned-Column alignment and
    # harmonious green-diff styling over added lines).
    let railLeftPx = int(ceil(maxCodePx)) + 18
    if not sink.bandLeft.isNil:
      sink.bandLeft(railLeftPx)

    for ann in visible:
      let modelLine = ann.modelLine
      let srcText = doc.lines[modelLine - 1].text
      let lineEndPx = int(ceil(fdmGetOffsetForColumn(editor, modelLine, srcText.len + 1)))
      let rowLeftPx =
        if opts.labelAlignment == olaAlignedColumn: railLeftPx
        else: lineEndPx + 14
      let surfCls = reviewDiffSurfaceClass(doc, modelLine)
      let washCls = reviewValueBandWashClass(doc, modelLine)

      let hostDiv = roCreateEl("div",
        "review-flow-band-host review-flow-band-beside ct-omni-default-widget-host" &
        (if washCls.len > 0: " " & washCls else: "") &
        (if surfCls.len > 0: " " & surfCls else: ""))
      hostDiv.setAttribute(cstring"id", cstring(fmt"review-flow-band-{scope}-{modelLine}"))
      let rowDiv = roCreateEl("div", "ct-omni-default-row")
      roSetStyle(rowDiv, "marginLeft", $rowLeftPx & "px")
      rowDiv.setAttribute(cstring"data-flow-line", cstring($modelLine))
      rowDiv.setAttribute(cstring"data-label-left-px", cstring($rowLeftPx))

      let exprVals = chipsToFlowExprValues(ann.values)
      for idx, v in exprVals:
        let (mode, rawVal) = filterExprMode(v, opts.valueFilter)
        let trunc = rawVal.len > DefaultFlowInlineMaxChars
        let chip = buildProductionValueChip(
          scope = scope, lineIdx = modelLine, chipIdx = idx,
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
          onShowFull = nil)
        rowDiv.appendChild(chip)
        let chipKey = (sourceLine: ann.sourceLine, name: v.name)
        if changedChipDelays.hasKey(chipKey):
          fdmScheduleValueChangePulse(
            chip, cstring(FlowValueChangedClass), changedChipDelays[chipKey])
        elif chipKey in changedChips:
          fdmScheduleValueChangePulse(chip, cstring(FlowValueChangedClass))

      hostDiv.appendChild(rowDiv)
      let wid = udContentWidget(
        cstring(fmt"review-flow-band-{scope}-{modelLine}"),
        cast[dom.Node](hostDiv), modelLine)
      editor.udAddContentWidget(wid)
      if not sink.widget.isNil:
        sink.widget(wid)

  of odmInline:
    # Mode 2: Production Inline token-level `after` `injectedText` inlays
    # (`.ct-flow-inline-inlay` + `.ct-omni-on-added` over green lines!).
    var decs: seq[JsObject] = @[]
    for ann in visible:
      let modelLine = ann.modelLine
      let srcText = doc.lines[modelLine - 1].text
      let surfCls = reviewDiffSurfaceClass(doc, modelLine)
      let surfSuffix = if surfCls.len > 0: " " & surfCls else: ""
      let exprVals = chipsToFlowExprValues(ann.values)
      let inlays = computeInlineInlayPlacements(
        srcText, exprVals, filter = opts.valueFilter,
        maxValueChars = DefaultFlowInlineMaxChars)

      var placedNames = initHashSet[string]()
      for inlay in inlays:
        placedNames.incl(inlay.name)
        let col = inlay.anchorColumn
        let nextCh = if col >= 1 and col <= srcText.len: srcText[col - 1] else: ' '
        let tightRightCls =
          if nextCh in {',', ';'}: " ct-flow-inline-tight-r"
          elif nextCh in {')', ']', '}'}: " ct-flow-inline-paren-r"
          else: ""
        # Plain text in Monaco's markdown hover (`markdownText`): the name and
        # the value are the recording's.
        let hoverVal = cstring(markdownText(inlay.name & " = " & inlay.fullText))

        proc pushPart(anchorCol: int; txt, cls: string) =
          decs.add(js{
            range: js{
              startLineNumber: modelLine,
              startColumn: anchorCol,
              endLineNumber: modelLine,
              endColumn: anchorCol
            },
            options: js{
              showIfCollapsed: true,
              after: js{
                content: cstring(txt),
                inlineClassName: cstring(cls & surfSuffix),
                inlineClassNameAffectsLetterSpacing: true,
                cursorStops: 0
              },
              hoverMessage: js{ value: hoverVal }
            }
          })

        case inlay.mode
        of fvmBeforeAndAfter:
          pushPart(col, inlay.beforeText,
            "ct-flow-inline-inlay ct-flow-inline-changed ct-flow-inline-seg-l ct-flow-inline-seg-before")
          pushPart(col, "=>",
            "ct-flow-inline-inlay ct-flow-inline-changed ct-flow-inline-seg-m ct-flow-inline-seg-arrow")
          pushPart(col, inlay.afterText,
            "ct-flow-inline-inlay ct-flow-inline-changed ct-flow-inline-seg-r ct-flow-inline-seg-after" & tightRightCls)
        of fvmAfter:
          pushPart(col, "=>",
            "ct-flow-inline-inlay ct-flow-inline-write ct-flow-inline-seg-l ct-flow-inline-seg-arrow")
          pushPart(col, inlay.afterText,
            "ct-flow-inline-inlay ct-flow-inline-write ct-flow-inline-seg-r ct-flow-inline-seg-after" & tightRightCls)
        of fvmBefore:
          pushPart(col, "=" & inlay.displayText,
            "ct-flow-inline-inlay" & tightRightCls)

      # Fallback for implicit expression/return chips (e.g. Noir `false` tail
      # return whose chip name `"return"` is not a literal token in `srcText`):
      # anchor right after the trimmed expression end so no value is dropped.
      let trimEndCol = srcText.strip(leading = false, trailing = true).len + 1
      for v in exprVals:
        if v.name in placedNames: continue
        let (mode, rawVal) = filterExprMode(v, opts.valueFilter)
        let prefix = if mode == fvmAfter: "=>" else: "="
        # Plain text in Monaco's markdown hover (`markdownText`).
        let hoverVal = cstring(markdownText(v.name & " = " & rawVal))
        decs.add(js{
          range: js{
            startLineNumber: modelLine,
            startColumn: trimEndCol,
            endLineNumber: modelLine,
            endColumn: trimEndCol
          },
          options: js{
            showIfCollapsed: true,
            after: js{
              content: cstring(prefix & rawVal),
              inlineClassName: cstring("ct-flow-inline-inlay ct-flow-inline-write" & surfSuffix),
              inlineClassNameAffectsLetterSpacing: true,
              cursorStops: 0
            },
            hoverMessage: js{ value: hoverVal }
          }
        })

    if not sink.inlineDecos.isNil:
      sink.inlineDecos(decs)

  of odmTimeline:
    # Mode 3: Production Timeline visualization inside LiveDiff:
    # - Shared vertical label rail + value/table rail aligned across all lines
    # - Single-variable lines rendered inline with hairline leader + right-aligned
    #   label pill; multi-variable lines rendered on sub-line ViewZones with
    #   rounded SVG elbow connectors & inherited green diff wash
    # - Loop lines render one clickable iteration column per recorded pass
    #   (`ann.columns`), highlighting the selected pass and showing recessed
    #   empty cells where a conditional line was skipped
    # - Exact 8.0px connector-to-label gap enforced by `fdmSyncConnectorEndpoints`
    var maxNameLen = 4
    for ann in visible:
      for c in ann.values:
        if c.name.len > maxNameLen: maxNameLen = c.name.len
    let labelColBudget = max(float(maxNameLen) * (cw * 0.78) + 28.0, 56.0)
    let tableStartPx = int(ceil(min(
      max(maxCodePx + labelColBudget + 18.0, 280.0),
      max(300.0, contentW - 190.0))))
    let tableViewportPx = max(160.0, contentW - float(tableStartPx) - 20.0)
    let labelRightPx = float(tableStartPx) - 8.0
    if not sink.bandLeft.isNil:
      sink.bandLeft(tableStartPx)

    proc buildTimelineLabelPill(varName: string): dom.Element =
      let pill = roCreateEl("span", "ct-omni-value ct-flow-loop-init-cell ct-flow-nonloop-label-pill")
      let nm = roCreateEl("span", "ct-flow-loop-init-name")
      roText(nm, varName)
      pill.appendChild(nm)
      pill

    proc buildValueOrLoopTrack(ann: ReviewValueAnnotation; varName: string;
                               fallbackVal: FlowExprValueInput;
                               idx: int): dom.Element =
      if ann.loop > 0 and ann.columns.len > 0:
        # `ct-flow-loop-table-scroll` places the table on the right, as the
        # stories' Timeline does; `ct-flow-loop-scroll-box` only carries the
        # diff washes and has no layout of its own.
        let scrollBox = roCreateEl("div", "ct-flow-loop-table-scroll ct-flow-loop-scroll-box")
        roSetStyle(scrollBox, "left", fmt"{tableStartPx}px")
        roSetStyle(scrollBox, "width", fmt"{tableViewportPx:.1f}px")
        let trackEl = roCreateEl("div", "ct-flow-loop-cells-track")
        trackEl.setAttribute(cstring"data-loop-id", cstring($ann.loop))
        trackEl.setAttribute(cstring"data-flow-var", cstring(varName))
        let colCount = ann.columns.len
        let colW = max(56.0, min(92.0, tableViewportPx / float(max(1, colCount))))
        for col in ann.columns:
          var foundText = ""
          var found = false
          for vc in col.values:
            if vc.name == varName:
              let exprV = chipToFlowExprValue(vc)
              let (_, txt) = filterExprMode(exprV, opts.valueFilter)
              foundText = txt
              found = true
              break
          let cellCls = "ct-flow-loop-val-cell" &
            (if col.selected: " is-active-iter" else: "") &
            (if not found: " is-not-taken" else: "")
          let cell = roCreateEl("div", cellCls)
          roSetStyle(cell, "width", fmt"{colW:.1f}px")
          cell.setAttribute(cstring"data-iter", cstring($col.iteration))
          if found:
            roText(cell, foundText)
          roStopMouseDown(cell)
          if not onSelectLoopIter.isNil:
            roBindClick(cell, passClick(onSelectLoopIter, ann.loop, col.iteration))
          trackEl.appendChild(cell)
        scrollBox.appendChild(trackEl)
        scrollBox
      else:
        let valWrap = roCreateEl("div", "ct-flow-nonloop-val-wrap")
        roSetStyle(valWrap, "position", "absolute")
        roSetStyle(valWrap, "top", "0")
        roSetStyle(valWrap, "bottom", "0")
        roSetStyle(valWrap, "left", fmt"{tableStartPx}px")
        roSetStyle(valWrap, "maxWidth", fmt"{int(max(120.0, tableViewportPx))}px")
        roSetStyle(valWrap, "display", "flex")
        roSetStyle(valWrap, "alignItems", "center")
        roSetStyle(valWrap, "pointerEvents", "auto")
        let (mode, rawVal) = filterExprMode(fallbackVal, opts.valueFilter)
        let chip = buildProductionValueChip(
          scope = scope, lineIdx = ann.modelLine, chipIdx = idx,
          name = fallbackVal.name,
          displayText = rawVal,
          beforeText = fallbackVal.beforeText,
          afterText = fallbackVal.afterText,
          mode = mode,
          changed = (mode == fvmBeforeAndAfter),
          truncated = rawVal.len > DefaultFlowInlineMaxChars,
          fullValue = rawVal,
          tooltip = fallbackVal.tooltip,
          includeName = false,
          maxWidthCss = fmt"{int(max(120.0, tableViewportPx))}px",
          onShowFull = nil)
        valWrap.appendChild(chip)
        let chipKey = (sourceLine: ann.sourceLine, name: fallbackVal.name)
        if changedChipDelays.hasKey(chipKey):
          fdmScheduleValueChangePulse(
            chip, cstring(FlowValueChangedClass), changedChipDelays[chipKey])
        elif chipKey in changedChips:
          fdmScheduleValueChangePulse(chip, cstring(FlowValueChangedClass))
        valWrap

    # Every position the rows need is read BEFORE any widget or zone is added.
    # Asking the editor for a position right after adding one makes it lay
    # itself out again first; read per row, interleaved with the adds, that
    # cost the main editor's Timeline ~150 ms a redraw.
    var offsetCache = initTable[(int, int), float]()
    proc offsetAt(line, col: int): float =
      if (line, col) notin offsetCache:
        offsetCache[(line, col)] = fdmGetOffsetForColumn(editor, line, col)
      offsetCache[(line, col)]
    for ann in visible:
      let srcText = doc.lines[ann.modelLine - 1].text
      let exprVals = chipsToFlowExprValues(ann.values)
      if exprVals.len == 0: continue
      discard offsetAt(ann.modelLine, srcText.len + 1)
      for ma in computeMultilineAnnotations(
          srcText, exprVals, charWidthPx = cw, filter = opts.valueFilter,
          maxValueChars = DefaultFlowInlineMaxChars, includeName = false):
        if ma.foundInSource:
          discard offsetAt(ann.modelLine, ma.targetCol + 1)

    for ann in visible:
      let modelLine = ann.modelLine
      let srcText = doc.lines[modelLine - 1].text
      let surfCls = reviewDiffSurfaceClass(doc, modelLine)
      let surfSuffix = if surfCls.len > 0: " " & surfCls else: ""
      let exprVals = chipsToFlowExprValues(ann.values)
      if exprVals.len == 0: continue

      let mlAnns = computeMultilineAnnotations(
        srcText, exprVals, charWidthPx = cw, filter = opts.valueFilter,
        maxValueChars = DefaultFlowInlineMaxChars, includeName = false)
      if mlAnns.len == 0: continue

      let lineEndPx = offsetAt(modelLine, srcText.len + 1)
      let firstEstW = estimateLabelPillWidth(mlAnns[0].name, cw)
      let availGap = float(tableStartPx) - lineEndPx
      let canRenderInline = (mlAnns.len == 1) and (availGap >= firstEstW + 16.0)

      if canRenderInline:
        let ma = mlAnns[0]
        var origExpr = exprVals[0]
        for ev in exprVals:
          if ev.name == ma.name:
            origExpr = ev
            break
        let showLeader = availGap >= firstEstW + 24.0
        let hostDiv = roCreateEl("div",
          "review-flow-band-host review-flow-band-beside ct-flow-loop-inline-widget-host" & surfSuffix)
        hostDiv.setAttribute(cstring"id", cstring(fmt"review-flow-band-{scope}-{modelLine}"))
        let inlineRow = roCreateEl("div", "ct-flow-loop-inline-row" & surfSuffix)
        roSetStyle(inlineRow, "width", fmt"{float(tableStartPx) + tableViewportPx:.1f}px")
        inlineRow.setAttribute(cstring"data-flow-line", cstring($modelLine))
        inlineRow.setAttribute(cstring"data-flow-var", cstring(ma.name))

        if showLeader:
          let leaderStart = lineEndPx + 10.0
          let leaderEnd = labelRightPx - firstEstW - ConnectorLabelGapPx
          if leaderEnd - leaderStart > 4.0:
            let leader = roCreateEl("span", "ct-flow-loop-inline-leader")
            leader.setAttribute(cstring"data-leader-start", cstring(fmt"{leaderStart:.3f}"))
            roSetStyle(leader, "left", fmt"{leaderStart:.1f}px")
            roSetStyle(leader, "width", fmt"{leaderEnd - leaderStart:.1f}px")
            inlineRow.appendChild(leader)

        let lblWrap = roCreateEl("div", "ct-flow-loop-label-wrap")
        roSetStyle(lblWrap, "left", fmt"{labelRightPx:.1f}px")
        lblWrap.appendChild(buildTimelineLabelPill(ma.name))
        inlineRow.appendChild(lblWrap)

        inlineRow.appendChild(buildValueOrLoopTrack(ann, ma.name, origExpr, 0))
        hostDiv.appendChild(inlineRow)

        let wid = udContentWidget(
          cstring(fmt"review-flow-band-{scope}-{modelLine}"),
          cast[dom.Node](hostDiv), modelLine)
        editor.udAddContentWidget(wid)
        if not sink.widget.isNil:
          sink.widget(wid)
      else:
        let zoneH = ReviewTimelineTopPad + mlAnns.len * ReviewTimelineStride + ReviewTimelineBotPad
        let zoneEl = roCreateEl("div", "flow-view-zone ct-flow-ml-zone ct-flow-loop-var-zone" & surfSuffix)
        zoneEl.setAttribute(cstring"id", cstring(fmt"review-flow-band-{scope}-{modelLine}"))
        zoneEl.setAttribute(cstring"data-flow-line", cstring($modelLine))
        zoneEl.setAttribute(cstring"data-flow-var-count", cstring($mlAnns.len))
        appendIndentGuidesToZone(editor, zoneEl, modelLine, sourceLines, tabSize = 4)

        for idx, ma in mlAnns:
          var origExpr = exprVals[min(idx, exprVals.high)]
          for ev in exprVals:
            if ev.name == ma.name:
              origExpr = ev
              break
          let topPx = ReviewTimelineTopPad + ma.rowIndex * ReviewTimelineStride
          let subEl = roCreateEl("div", "ct-flow-ml-subline ct-flow-loop-var-subline")
          subEl.setAttribute(cstring"data-flow-line", cstring($modelLine))
          subEl.setAttribute(cstring"data-flow-var", cstring(ma.name))
          subEl.setAttribute(cstring"data-flow-row-index", cstring($ma.rowIndex))
          roSetStyle(subEl, "top", $topPx & "px")
          roSetStyle(subEl, "height", $ReviewTimelineBoxH & "px")

          let chipEstW = estimateLabelPillWidth(ma.name, cw)
          if ma.foundInSource:
            let varX = offsetAt(modelLine, ma.targetCol + 1)
            let stemX = varX + cw * 0.5
            let rowCenterY = float(topPx) + float(ReviewTimelineBoxH) * 0.5
            let elbowEnd = labelRightPx - chipEstW - ConnectorLabelGapPx
            if elbowEnd > stemX + 4.0:
              zoneEl.appendChild(buildElbowTConnectorSvg(
                stemX, elbowEnd, 2.0, rowCenterY, ma.name, ma.rowIndex))

          let lblWrap = roCreateEl("div", "ct-flow-loop-label-wrap")
          roSetStyle(lblWrap, "left", fmt"{labelRightPx:.1f}px")
          lblWrap.setAttribute(cstring"data-flow-var", cstring(ma.name))
          lblWrap.setAttribute(cstring"data-flow-row-index", cstring($ma.rowIndex))
          lblWrap.appendChild(buildTimelineLabelPill(ma.name))
          subEl.appendChild(lblWrap)

          subEl.appendChild(buildValueOrLoopTrack(ann, ma.name, origExpr, idx))
          zoneEl.appendChild(subEl)

        let zid = editor.udAddViewZone(js{
          afterLineNumber: modelLine,
          heightInPx: zoneH,
          domNode: cast[dom.Node](zoneEl)
        })
        if not sink.zone.isNil:
          sink.zone(zid)

    if not rootEl.isNil:
      fdmSyncConnectorEndpoints(rootEl, ConnectorLabelGapPx)
      fdmRequestAnimFrame(proc() =
        fdmSyncConnectorEndpoints(rootEl, ConnectorLabelGapPx))

proc buildReviewLoopControlZoneDom*(
    editor: MonacoEditor;
    doc: DiffDocument;
    scope: int;
    zone: ReviewLoopZone;
    onSetIteration: proc(functionKey: string; loopIndex, nextIter: int)):
    tuple[domNode: dom.Node, sliderTrack: dom.Node] =
  ## Builds a LiveDiff loop iteration header using the exact shipped Omniscience
  ## `renderFlowLoopControl` + `noUiSlider` component.
  let maxIter = max(0, zone.total - 1)
  let curIter = clamp(zone.iteration, 0, maxIter)
  let surfCls = reviewEmbeddedHeaderSurfaceClass(doc, zone.afterLineNumber, zone.firstModelLine)
  let zoneEl = roCreateEl("div",
    "flow-view-zone ct-flow-loop-hdr-zone" &
    (if surfCls.len > 0: " " & surfCls else: ""))
  zoneEl.setAttribute(cstring"id",
    cstring("review-loop-selector-" & $scope & "-" & zone.functionKey & "-" & $zone.loopIndex))
  zoneEl.setAttribute(cstring"data-function", cstring(zone.functionKey))
  zoneEl.setAttribute(cstring"data-loop", cstring($zone.loopIndex))
  zoneEl.setAttribute(cstring"data-iteration", cstring($curIter))
  zoneEl.setAttribute(cstring"data-total", cstring($zone.total))

  var sourceLines: seq[string] = @[]
  for ln in doc.lines: sourceLines.add(ln.text)
  appendIndentGuidesToZone(editor, zoneEl, max(1, zone.afterLineNumber), sourceLines, tabSize = 4)

  let ctrlWrap = roCreateEl("div", "ct-flow-loop-hdr-controls")
  let firstLineText =
    if zone.firstModelLine >= 1 and zone.firstModelLine <= doc.lines.len:
      doc.lines[zone.firstModelLine - 1].text
    else: ""
  var leadSpaces = 0
  while leadSpaces < firstLineText.len and firstLineText[leadSpaces] == ' ':
    inc leadSpaces
  let indentPx = fdmGetOffsetForColumn(editor, zone.firstModelLine, leadSpaces + 1)
  roSetStyle(ctrlWrap, "left", fmt"{indentPx:.1f}px")

  let fnKey = zone.functionKey
  let lpIdx = zone.loopIndex
  let loopCtrl = renderFlowLoopControl[WebRenderer, isonim_dom.Element](
    WebRenderer(),
    FlowLoopControl(
      position: zone.firstModelLine,
      stepCount: zone.total,
      live: true,
      iteration: curIter,
      allIterations: maxIter,
      canBack: curIter > 0,
      canForward: curIter < maxIter),
    @[],
    FlowLoopControlHandlers(
      onBack: proc(inp: FlowInput) =
        inp.prevent = true; inp.stop = true
        if curIter > 0: onSetIteration(fnKey, lpIdx, curIter - 1),
      onForward: proc(inp: FlowInput) =
        inp.prevent = true; inp.stop = true
        if curIter < maxIter: onSetIteration(fnKey, lpIdx, curIter + 1),
      onCommit: proc(it: int; viaBlur: bool) =
        onSetIteration(fnKey, lpIdx, clamp(it, 0, maxIter))))
  let ctrlNode = cast[dom.Node](loopCtrl)
  roStopMouseDown(ctrlNode)
  ctrlWrap.appendChild(ctrlNode)

  var sliderTrack: dom.Node = nil
  if zone.total > 2:
    let contentW = max(520.0, float(editor.udContentWidth()))
    let sliderHost = roCreateEl("div", "ct-flow-loop-hdr-slider-host is-inline-slider")
    let inlineSliderW = min(220.0, max(110.0, contentW - indentPx - 280.0))
    roSetStyle(sliderHost, "width", fmt"{inlineSliderW:.1f}px")
    let sliderContainer = flowLoopSliderContainerDom(
      cstring(fmt"ct-review-loop-slider-{scope}-{lpIdx}"), "")
    sliderTrack = sliderContainer.firstChild
    sliderHost.appendChild(sliderContainer)
    roStopMouseDown(sliderHost)
    ctrlWrap.appendChild(sliderHost)
    discard ensureFlowLoopSliderWhenLaidOut(sliderTrack, maxIter, curIter, proc(it: int) =
      onSetIteration(fnKey, lpIdx, clamp(it, 0, maxIter)))
  zoneEl.appendChild(ctrlWrap)

  (cast[dom.Node](zoneEl), sliderTrack)

proc roSetInnerHtml(el: dom.Element; html: cstring) {.importjs: "#.innerHTML = #".}
proc roBindInputCommit(field: dom.Element; minVal, maxVal: int;
                       onCommit: proc(v: int)) {.importjs: """
  (function(el, minV, maxV, cb) {
    if (!el) return;
    var parseVal = function() {
      var n = parseInt((el.value || '').trim(), 10);
      if (isNaN(n)) return minV;
      if (n < minV) n = minV;
      if (n > maxV) n = maxV;
      return n;
    };
    el.addEventListener('mousedown', function(e) { e.stopPropagation(); });
    el.addEventListener('click', function(e) { e.stopPropagation(); });
    el.addEventListener('keydown', function(e) {
      e.stopPropagation();
      if (e.key === 'Enter') {
        e.preventDefault();
        var n = parseVal();
        el.value = String(n);
        cb(n);
      } else if (e.key === 'Escape') {
        e.preventDefault();
        el.blur();
      }
    });
    el.addEventListener('blur', function() {
      var n = parseVal();
      el.value = String(n);
      cb(n);
    });
  })(#, #, #, #)
""".}

proc buildReviewInvocationControlZoneDom*(
    editor: MonacoEditor;
    doc: DiffDocument;
    scope: int;
    zone: ReviewInvocationZone;
    onSetOrdinal: proc(functionKey: string; nextOrdinal: int)):
    tuple[domNode: dom.Node, sliderTrack: dom.Node] =
  ## Builds a LiveDiff function-execution (`n / m`) selector matching the exact
  ## visual design of the shipped loop iteration selector (`renderFlowLoopControl`
  ## + `noUiSlider`): borderless matte chevron buttons, editable tabular-nums
  ## counter pill (`call [ 1 ] of 2`), and subtle track slider when `total > 1`.
  let total = max(1, zone.total)
  let curOrd = clamp(zone.ordinal, 0, total - 1)
  let curHuman = curOrd + 1
  let surfCls = reviewEmbeddedHeaderSurfaceClass(doc, zone.afterLineNumber, zone.firstModelLine)
  let zoneEl = roCreateEl("div",
    "flow-view-zone ct-flow-loop-hdr-zone review-flow-selector review-invocation-selector" &
    (if surfCls.len > 0: " " & surfCls else: ""))
  zoneEl.setAttribute(cstring"id",
    cstring("review-invocation-selector-" & $scope & "-" & zone.functionKey))
  zoneEl.setAttribute(cstring"data-function", cstring(zone.functionKey))
  zoneEl.setAttribute(cstring"data-ordinal", cstring($curOrd))
  zoneEl.setAttribute(cstring"data-total", cstring($total))
  zoneEl.setAttribute(cstring"title", cstring(invocationSelectorLabel(zone)))

  var sourceLines: seq[string] = @[]
  for ln in doc.lines: sourceLines.add(ln.text)
  appendIndentGuidesToZone(editor, zoneEl, max(1, zone.afterLineNumber), sourceLines, tabSize = 4)

  let ctrlWrap = roCreateEl("div", "ct-flow-loop-hdr-controls")
  let firstLineText =
    if zone.firstModelLine >= 1 and zone.firstModelLine <= doc.lines.len:
      doc.lines[zone.firstModelLine - 1].text
    else: ""
  var leadSpaces = 0
  while leadSpaces < firstLineText.len and firstLineText[leadSpaces] == ' ':
    inc leadSpaces
  let indentPx = fdmGetOffsetForColumn(editor, zone.firstModelLine, leadSpaces + 1)
  roSetStyle(ctrlWrap, "left", fmt"{indentPx:.1f}px")

  let container = roCreateEl("div", "flow-multiline-value-container ct-flex ct-p-0")
  let fnKey = zone.functionKey

  # Previous execution button (matching `.flow-loop-button`)
  let prevBtn = roCreateEl("button",
    "flow-loop-button ct-btn ct-btn-icon ct-btn-xs review-flow-step review-invocation-prev" &
    (if curOrd <= 0: " ct-btn-disabled" else: ""))
  prevBtn.setAttribute(cstring"type", cstring"button")
  prevBtn.setAttribute(cstring"aria-label", cstring("Previous call of " & fnKey))
  prevBtn.setAttribute(cstring"title", cstring("Previous call (" & fnKey & ")"))
  roSetInnerHtml(prevBtn, cstring"""<svg viewBox="0 0 16 16" width="12" height="12" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M10 3.5L5.5 8 10 12.5"/></svg>""")
  if curOrd <= 0:
    prevBtn.setAttribute(cstring"disabled", cstring"disabled")
  else:
    roStopMouseDown(prevBtn)
    roBindClick(prevBtn, proc() = onSetOrdinal(fnKey, curOrd - 1))
  container.appendChild(prevBtn)

  # Center matte pill (matching `.ct-omniscience-loop` + editable `.flow-loop-textarea`)
  let pill = roCreateEl("span", "ct-omniscience-loop review-flow-label review-invocation-label")
  let prefixSpan = roCreateEl("span", "flow-parallel-loop-iteration-start")
  roText(prefixSpan, "call")
  pill.appendChild(prefixSpan)

  let digits = max(1, ($total).len)
  let field = roCreateEl("input", "flow-loop-textarea ct-review-invocation-input")
  field.setAttribute(cstring"type", cstring"text")
  field.setAttribute(cstring"inputmode", cstring"numeric")
  field.setAttribute(cstring"aria-label", cstring(fnKey & " call number"))
  field.setAttribute(cstring"maxlength", cstring($digits))
  field.setAttribute(cstring"value", cstring($curHuman))
  roSetStyle(field, "width", $(digits + 1) & "ch")
  roSetStyle(field, "textAlign", "center")
  if total <= 1:
    field.setAttribute(cstring"readonly", cstring"readonly")
  else:
    roBindInputCommit(field, 1, total, proc(humanIdx: int) =
      let nextOrd = clamp(humanIdx - 1, 0, total - 1)
      if nextOrd != curOrd:
        onSetOrdinal(fnKey, nextOrd))
  pill.appendChild(field)

  let suffixSpan = roCreateEl("span", "flow-parallel-loop-iteration-end")
  roText(suffixSpan, "of " & $total)
  pill.appendChild(suffixSpan)
  container.appendChild(pill)

  # Next execution button (matching `.flow-loop-button`)
  let nextBtn = roCreateEl("button",
    "flow-loop-button ct-btn ct-btn-icon ct-btn-xs review-flow-step review-invocation-next" &
    (if curOrd >= total - 1: " ct-btn-disabled" else: ""))
  nextBtn.setAttribute(cstring"type", cstring"button")
  nextBtn.setAttribute(cstring"aria-label", cstring("Next call of " & fnKey))
  nextBtn.setAttribute(cstring"title", cstring("Next call (" & fnKey & ")"))
  roSetInnerHtml(nextBtn, cstring"""<svg viewBox="0 0 16 16" width="12" height="12" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M6 3.5L10.5 8 6 12.5"/></svg>""")
  if curOrd >= total - 1:
    nextBtn.setAttribute(cstring"disabled", cstring"disabled")
  else:
    roStopMouseDown(nextBtn)
    roBindClick(nextBtn, proc() = onSetOrdinal(fnKey, curOrd + 1))
  container.appendChild(nextBtn)

  roStopMouseDown(container)
  ctrlWrap.appendChild(container)

  var sliderTrack: dom.Node = nil
  if total > 2:
    let contentW = max(520.0, float(editor.udContentWidth()))
    let sliderHost = roCreateEl("div", "ct-flow-loop-hdr-slider-host is-inline-slider")
    let inlineSliderW = min(140.0, max(76.0, contentW - indentPx - 280.0))
    roSetStyle(sliderHost, "width", fmt"{inlineSliderW:.1f}px")
    let sliderContainer = flowLoopSliderContainerDom(
      cstring(fmt"ct-review-inv-slider-{scope}-{fnKey}"), "")
    sliderTrack = sliderContainer.firstChild
    sliderHost.appendChild(sliderContainer)
    roStopMouseDown(sliderHost)
    ctrlWrap.appendChild(sliderHost)
    discard ensureFlowLoopSliderWhenLaidOut(sliderTrack, total - 1, curOrd, proc(ord: int) =
      let nextOrd = clamp(ord, 0, total - 1)
      if nextOrd != curOrd:
        onSetOrdinal(fnKey, nextOrd))

  zoneEl.appendChild(ctrlWrap)
  (cast[dom.Node](zoneEl), sliderTrack)

proc installReviewHunkExpansionAffordancesJs(diffEditor: js; hostId: cstring) {.importjs: """
  (function(diffEditor, hostId) {
    if (!diffEditor || !hostId) return;
    var host = document.getElementById(hostId);
    if (!host) return;

    var STEP = 10;
    var svgDown = '<svg viewBox="0 0 16 16" width="12" height="12" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M8 3v9M4.5 8.5L8 12l3.5-3.5"/></svg>';
    var svgUp = '<svg viewBox="0 0 16 16" width="12" height="12" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M8 13V4M4.5 7.5L8 4l3.5 3.5"/></svg>';
    var svgAll = '<svg viewBox="0 0 16 16" width="12" height="12" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M5 6l3-3 3 3M5 10l3 3 3-3"/></svg>';

    var getRegions = function() {
      try {
        var model = diffEditor._diffModel && diffEditor._diffModel.get && diffEditor._diffModel.get();
        var regs = model && model.unchangedRegions && model.unchangedRegions.get();
        return Array.isArray(regs) ? regs : [];
      } catch (_) { return []; }
    };

    var getModLineCount = function() {
      try {
        var me = diffEditor.getModifiedEditor && diffEditor.getModifiedEditor();
        var m = me && me.getModel && me.getModel();
        return m ? m.getLineCount() : 0;
      } catch (_) { return 0; }
    };

    var syncGutterLeft = function() {
      var curHost = document.getElementById(hostId);
      if (!curHost) return;
      var modEl = curHost.querySelector('.monaco-editor.modified-in-monaco-diff-editor');
      if (!modEl) return;
      var modEditor = diffEditor.getModifiedEditor && diffEditor.getModifiedEditor();
      var contentLeft = 0;
      try {
        if (modEditor && typeof modEditor.getLayoutInfo === 'function') {
          var li = modEditor.getLayoutInfo();
          if (li && typeof li.contentLeft === 'number') contentLeft = Math.round(li.contentLeft);
        }
      } catch (_) {}
      if (contentLeft <= 0) {
        var marginEl = modEl.querySelector('.margin');
        if (marginEl) contentLeft = Math.round(marginEl.offsetWidth || 0);
      }
      if (contentLeft > 0) {
        modEl.style.setProperty('--ct-diff-gutter-left', contentLeft + 'px');
      }
    };

    var enhance = function() {
      var curHost = document.getElementById(hostId);
      if (!curHost) return;
      var modEl = curHost.querySelector('.monaco-editor.modified-in-monaco-diff-editor');
      if (!modEl) return;
      syncGutterLeft();
      var widgets = Array.prototype.slice.call(modEl.querySelectorAll('.diff-hidden-lines'));
      if (widgets.length === 0) return;
      widgets.sort(function(a, b) {
        return a.getBoundingClientRect().top - b.getBoundingClientRect().top;
      });
      var modEditor = diffEditor.getModifiedEditor && diffEditor.getModifiedEditor();
      var regions = getRegions();
      var totalLines = getModLineCount();

      // Match each visible `.diff-hidden-lines` widget to its EXACT UnchangedRegion
      // by document Y position (immune to Monaco viewport virtualization, scroll
      // position, or already-expanded regions with hidden === 0).
      var activeRegs = [];
      for (var ri = 0; ri < regions.length; ri++) {
        var reg = regions[ri];
        if (!reg) continue;
        var vt = (reg.visibleLineCountTop && reg.visibleLineCountTop.get) ? reg.visibleLineCountTop.get() : 0;
        var vb = (reg.visibleLineCountBottom && reg.visibleLineCountBottom.get) ? reg.visibleLineCountBottom.get() : 0;
        var hid = Math.max(0, (reg.lineCount | 0) - vt - vb);
        if (hid <= 0) continue;
        var sLn = (typeof reg.modifiedLineNumber === 'number')
          ? (reg.modifiedLineNumber | 0)
          : (reg.modifiedStartLineNumber | 0);
        var anchorLn = Math.max(1, sLn + vt);
        var docY = (modEditor && typeof modEditor.getTopForLineNumber === 'function')
          ? modEditor.getTopForLineNumber(anchorLn)
          : -1;
        activeRegs.push({ idx: ri, reg: reg, hidden: hid, startLn: sLn, endLn: sLn + (reg.lineCount | 0), docY: docY });
      }
      var usedReg = {};

      for (var i = 0; i < widgets.length; i++) {
        var w = widgets[i];
        var vzWrap = w.closest ? w.closest('[monaco-view-zone]') : w.parentElement;
        var wTop = vzWrap ? parseFloat(vzWrap.style.top) : NaN;
        // Also parse Monaco's own hidden-line count text (e.g. "4 hidden lines")
        // as an exact tie-breaker when two regions are near each other.
        var nativeHidden = -1;
        var centerProbe = w.querySelector(':scope > .center');
        if (centerProbe) {
          var rawText = '';
          for (var ci = 0; ci < centerProbe.childNodes.length; ci++) {
            var cn = centerProbe.childNodes[ci];
            if (cn.nodeType === 1 && cn.classList && cn.classList.contains('ct-diff-expand-bar')) continue;
            rawText += (cn.textContent || '');
          }
          var m = /(\d+)\s+hidden/.exec(rawText);
          if (m) nativeHidden = parseInt(m[1], 10);
        }

        var chosen = null;
        var bestScore = Infinity;
        for (var ai = 0; ai < activeRegs.length; ai++) {
          var cand = activeRegs[ai];
          if (usedReg[cand.idx]) continue;
          var score = 0;
          if (nativeHidden > 0 && cand.hidden !== nativeHidden) {
            score += 100000;
          }
          if (!isNaN(wTop) && cand.docY >= 0) {
            score += Math.abs(cand.docY - wTop);
          } else {
            score += Math.abs(ai - i) * 50;
          }
          if (score < bestScore) {
            bestScore = score;
            chosen = cand;
          }
        }
        if (!chosen) continue;
        usedReg[chosen.idx] = true;

        var r = chosen.reg;
        var hidden = chosen.hidden;
        var startLn = chosen.startLn;
        var endLn = chosen.endLn;
        var isTopOfFile = startLn <= 1;
        var isBottomOfFile = totalLines > 0 && (endLn > totalLines);
        var canExpandDown = !isTopOfFile;
        var canExpandUp = !isBottomOfFile;

        var topEl = w.querySelector(':scope > .top');
        var botEl = w.querySelector(':scope > .bottom');
        if (topEl) {
          topEl.classList.add('ct-diff-expand-boundary');
          topEl.setAttribute('data-ct-expand-active', canExpandDown ? 'true' : 'false');
          topEl.setAttribute('title', canExpandDown
            ? ('Drag edge down or click to reveal more lines (' + hidden + ' hidden)')
            : (hidden + ' hidden lines above'));
        }
        if (botEl) {
          botEl.classList.add('ct-diff-expand-boundary');
          botEl.setAttribute('data-ct-expand-active', canExpandUp ? 'true' : 'false');
          botEl.setAttribute('title', canExpandUp
            ? ('Drag edge up or click to reveal more lines (' + hidden + ' hidden)')
            : (hidden + ' hidden lines below'));
        }

        var center = w.querySelector(':scope > .center');
        if (!center) continue;
        center.classList.add('ct-diff-expand-enhanced');

        var sig = chosen.idx + ':' + hidden + ':' + (canExpandDown ? 1 : 0) + ':' + (canExpandUp ? 1 : 0);
        var existing = center.querySelector(':scope > .ct-diff-expand-bar');
        if (existing && existing.getAttribute('data-ct-sig') === sig) {
          continue;
        }
        if (existing && existing.parentNode) {
          existing.parentNode.removeChild(existing);
        }

        var bar = document.createElement('div');
        bar.className = 'ct-diff-expand-bar';
        bar.setAttribute('data-ct-sig', sig);
        bar.setAttribute('data-ct-region', String(chosen.idx));
        bar.setAttribute('data-ct-hidden', String(hidden));
        bar.addEventListener('mousedown', function(e) { e.stopPropagation(); });

        (function(regionIdx, hiddenCount, downOk, upOk) {
          var mkBtn = function(cls, html, title, onAct) {
            var b = document.createElement('button');
            b.type = 'button';
            b.className = 'ct-diff-expand-btn ' + cls;
            b.innerHTML = html;
            b.title = title;
            b.addEventListener('mousedown', function(e) { e.stopPropagation(); });
            b.addEventListener('click', function(e) {
              e.preventDefault();
              e.stopPropagation();
              var curRegs = getRegions();
              var reg = curRegs[regionIdx];
              if (reg) { onAct(reg); }
            });
            return b;
          };

          var step = Math.min(STEP, hiddenCount);
          if (downOk && upOk && hiddenCount > STEP) {
            bar.appendChild(mkBtn(
              'is-dir-down',
              svgDown + '<span>+' + step + '</span>',
              'Expand ' + step + ' lines down from hunk above (or drag top edge)',
              function(reg) { if (reg.showMoreAbove) reg.showMoreAbove(step, undefined); }
            ));
          }

          var allIcon = (downOk && !upOk) ? svgDown : ((!downOk && upOk) ? svgUp : svgAll);
          var allText = 'Expand ' + hiddenCount + (hiddenCount === 1 ? ' line' : ' lines');
          bar.appendChild(mkBtn(
            'is-expand-all',
            allIcon + '<span>' + allText + '</span>',
            'Show all ' + hiddenCount + ' hidden lines',
            function(reg) {
              if (typeof reg.showAll === 'function') reg.showAll(undefined);
              else if (typeof reg.showMoreAbove === 'function') reg.showMoreAbove(hiddenCount, undefined);
              else if (typeof reg.showMoreBelow === 'function') reg.showMoreBelow(hiddenCount, undefined);
            }
          ));

          if (downOk && upOk && hiddenCount > STEP) {
            bar.appendChild(mkBtn(
              'is-dir-up',
              svgUp + '<span>+' + step + '</span>',
              'Expand ' + step + ' lines up from hunk below (or drag bottom edge)',
              function(reg) { if (reg.showMoreBelow) reg.showMoreBelow(step, undefined); }
            ));
          } else if (downOk && !upOk && hiddenCount > STEP) {
            bar.appendChild(mkBtn(
              'is-dir-down',
              svgDown + '<span>+' + step + '</span>',
              'Expand ' + step + ' lines down (or drag top edge)',
              function(reg) { if (reg.showMoreAbove) reg.showMoreAbove(step, undefined); }
            ));
          } else if (!downOk && upOk && hiddenCount > STEP) {
            bar.appendChild(mkBtn(
              'is-dir-up',
              svgUp + '<span>+' + step + '</span>',
              'Expand ' + step + ' lines up (or drag bottom edge)',
              function(reg) { if (reg.showMoreBelow) reg.showMoreBelow(step, undefined); }
            ));
          }

          var hint = document.createElement('span');
          hint.className = 'ct-diff-expand-drag-hint';
          hint.textContent = 'or drag edge';
          bar.appendChild(hint);
        })(chosen.idx, hidden, canExpandDown, canExpandUp);

        center.appendChild(bar);
      }
    };

    enhance();
    if (!host.__ctHunkExpandObs) {
      var queued = false;
      var obs = new MutationObserver(function() {
        if (queued) return;
        queued = true;
        requestAnimationFrame(function() {
          queued = false;
          enhance();
        });
      });
      obs.observe(host, { childList: true, subtree: true });
      host.__ctHunkExpandObs = obs;
      try {
        if (typeof diffEditor.onDidUpdateDiff === 'function') {
          diffEditor.onDidUpdateDiff(function() {
            enhance();
            requestAnimationFrame(enhance);
          });
        }
        var me = diffEditor.getModifiedEditor && diffEditor.getModifiedEditor();
        if (me && typeof me.onDidLayoutChange === 'function') {
          me.onDidLayoutChange(syncGutterLeft);
        }
      } catch (_) {}
    }
  })(#, #)
""".}

proc installReviewHunkExpansionAffordances*(diffEditor: js; hostId: string) =
  installReviewHunkExpansionAffordancesJs(diffEditor, cstring(hostId))
