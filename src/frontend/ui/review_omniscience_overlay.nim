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

func reviewDiffSurfaceClass*(doc: DiffDocument; modelLine: int): string =
  if modelLine <= 0 or modelLine > doc.lines.len:
    return ""
  case doc.lines[modelLine - 1].kind
  of dlkAdded: "ct-omni-on-added"
  of dlkRemoved: "ct-omni-on-removed"
  of dlkContext, dlkHunkHeader: ""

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
    onSelectLoopIter: proc(loopId, iter: int) = nil) =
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
        if (sourceLine: ann.sourceLine, name: v.name) in changedChips:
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
        let hoverVal = cstring(inlay.name & " = `" & inlay.fullText & "`")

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
        let hoverVal = cstring(v.name & " = `" & rawVal & "`")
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
        let scrollBox = roCreateEl("div", "ct-flow-loop-scroll-box")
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
            let capLoop = ann.loop
            let capIter = col.iteration
            roBindClick(cell, proc() = onSelectLoopIter(capLoop, capIter))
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
        if (sourceLine: ann.sourceLine, name: fallbackVal.name) in changedChips:
          fdmScheduleValueChangePulse(chip, cstring(FlowValueChangedClass))
        valWrap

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

      let lineEndPx = fdmGetOffsetForColumn(editor, modelLine, srcText.len + 1)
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
            let varX = fdmGetOffsetForColumn(editor, modelLine, ma.targetCol + 1)
            let stemX = varX + cw * 0.5
            let rowCenterY = float(topPx) + float(ReviewTimelineBoxH) * 0.5
            let elbowEnd = labelRightPx - chipEstW - ConnectorLabelGapPx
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
  let surfCls = reviewDiffSurfaceClass(doc, zone.firstModelLine)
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

  let contentW = max(520.0, float(editor.udContentWidth()))
  let sliderHost = roCreateEl("div", "ct-flow-loop-hdr-slider-host is-inline-slider")
  let inlineSliderW = min(220.0, max(110.0, contentW - indentPx - 280.0))
  roSetStyle(sliderHost, "width", fmt"{inlineSliderW:.1f}px")
  let sliderContainer = flowLoopSliderContainerDom(
    cstring(fmt"ct-review-loop-slider-{scope}-{lpIdx}"), "")
  let sliderTrack = sliderContainer.firstChild
  sliderHost.appendChild(sliderContainer)
  roStopMouseDown(sliderHost)
  ctrlWrap.appendChild(sliderHost)
  zoneEl.appendChild(ctrlWrap)

  if maxIter > 0:
    discard ensureFlowLoopSliderWhenLaidOut(sliderTrack, maxIter, curIter, proc(it: int) =
      onSetIteration(fnKey, lpIdx, clamp(it, 0, maxIter)))

  (cast[dom.Node](zoneEl), sliderTrack)
