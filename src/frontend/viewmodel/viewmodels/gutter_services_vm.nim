## viewmodels/gutter_services_vm.nim — Unified reactive headless ViewModel
## powering all four configurable gutter designs (`rail`, `nested`, `ide-full`,
## `compact`) from `c1dbc86012` across Desktop/Web (`SharedEditor` & `Monaco`),
## GPUI, and TUI (CTFEAT-M5 / GS-AREQ1, GS-AREQ2, GS-AREQ3).
##
## Combines:
## - `VcsGutterService` (async HEAD-vs-buffer hunks + live edit line-shift)
## - `LspGutterService` (non-blocking diagnostics + quick-fix lightbulb + build diagnostics)
## - `FoldingGutterService` (indentation + optional LSP fold ranges + collapse state)
## - Debug marks (breakpoints, conditional BPs, disabled BPs, tracepoints, BP+TP,
##   execution pointer, inspection cursor)
## - Search matches & active cursor line
## - `EditorChromeSettings` (gutter style, toggles, overview ruler)
##
## Into one viewport-bounded reactive `GutterSnapshot` whose reads complete in
## O(visibleLines) (< 0.1 ms) even when external git or LSP providers stall for
## seconds.
##
## Pure Nim (C and JS backends).

import std/[sets, tables]
import isonim/core/signals
import isonim/viewmodel

import ./editor_chrome_settings
import ./vcs_gutter_service
import ./lsp_gutter_service
import ./folding_gutter_service

export editor_chrome_settings
export vcs_gutter_service
export lsp_gutter_service
export folding_gutter_service

type
  GutterBreakpointEntry* = object
    line1*: int
    enabled*: bool
    conditional*: bool
    condition*: string

  GutterLineSnapshot* = object
    line1*: int
    debugGlyph*: DebugGlyphKind
    isExecutionLine*: bool
    isInspectionLine*: bool
    isCursorLine*: bool
    vcsChange*: VcsLineChangeKind
    diagnostic*: GutterDiagnosticKind
    hasQuickFix*: bool
    diagnosticTooltip*: string
    foldState*: GutterFoldState
    foldEndLine1*: int

  GutterSnapshot* = object
    filePath*: string
    uri*: string
    documentVersion*: uint64
    snapshotVersion*: uint64
    style*: GutterStyle
    showGitChanges*: bool
    showDiagnostics*: bool
    showFoldControls*: FoldControlsMode
    highlightActiveLineNumber*: bool
    lineCount*: int
    firstLine1*: int
    lastLine1*: int
    lines*: seq[GutterLineSnapshot]
    vcsLines*: Table[int, OverviewMarkerKind]
    diagnosticLines*: Table[int, GutterDiagnosticKind]
    overviewMarkers*: seq[OverviewMarker]
    errorCount*: int
    warningCount*: int
    infoCount*: int
    hintCount*: int
    quickFixCount*: int
    vcsChangedLineCount*: int
    vcsDegradedReason*: string
    lspDegradedReason*: string
    lspServerStatus*: LspServerStatus

  GutterServicesVM* = ref object of ViewModel
    vcs*: VcsGutterService
    lsp*: LspGutterService
    folding*: FoldingGutterService
    chromeSettings*: Signal[EditorChromeSettings]
    gutterStyle*: Signal[GutterStyle]
    snapshotVersion*: Signal[uint64]
    filePath*: string
    uri*: string
    currentText*: string
    lineCount*: int
    documentVersion*: uint64
    viewportFirstLine*: int
    viewportLastLine*: int
    cursorLine1*: int
    executionLine1*: int
    inspectionLine1*: int
    breakpoints*: Table[int, GutterBreakpointEntry]
    tracepoints*: HashSet[int]
    searchMatchLines*: seq[int]
    currentSearchLine1*: int
    suppressNotifyDepth: int
    onSnapshotChanged*: proc(version: uint64) {.closure.}

proc bumpSnapshot(vm: GutterServicesVM) =
  if vm.isNil or vm.suppressNotifyDepth > 0: return
  let next = vm.snapshotVersion.val + 1
  vm.snapshotVersion.val = next
  if not vm.onSnapshotChanged.isNil:
    vm.onSnapshotChanged(next)

proc createGutterServicesVM*(
    vcsProvider: VcsDiffProvider = nil;
    lspProvider = LspGutterProvider();
    foldProvider: LspFoldRangeProvider = nil;
    initialChrome = DefaultEditorChromeSettings;
    vcsDebounceMs = DefaultVcsDebounceMs;
    lspDebounceMs = DefaultLspDebounceMs;
    foldDebounceMs = DefaultFoldingDebounceMs): GutterServicesVM =
  let norm = initialChrome.normalized
  let vm = GutterServicesVM(
    chromeSettings: createSignal(norm),
    gutterStyle: createSignal(norm.gutter.style),
    snapshotVersion: createSignal(0'u64),
    cursorLine1: 1,
    viewportFirstLine: 1,
    viewportLastLine: 60,
    breakpoints: initTable[int, GutterBreakpointEntry](),
    tracepoints: initHashSet[int]()
  )
  let onChildChange = proc() =
    vm.bumpSnapshot()
  vm.vcs = newVcsGutterService(vcsProvider, vcsDebounceMs, onChildChange)
  vm.lsp = newLspGutterService(lspProvider, lspDebounceMs, onChildChange)
  vm.folding = newFoldingGutterService(foldProvider, debounceMs = foldDebounceMs,
                                       onChange = onChildChange)
  vm

# ---------------------------------------------------------------------------
# Chrome & Style Controls (4 styles from c1dbc86012)
# ---------------------------------------------------------------------------

proc setChromeSettings*(vm: GutterServicesVM; settings: EditorChromeSettings) =
  if vm.isNil: return
  let norm = settings.normalized
  vm.chromeSettings.val = norm
  vm.gutterStyle.val = norm.gutter.style
  vm.bumpSnapshot()

proc setGutterStyle*(vm: GutterServicesVM; style: GutterStyle) =
  if vm.isNil: return
  var s = vm.chromeSettings.val
  if s.gutter.style == style: return
  s.gutter.style = style
  vm.chromeSettings.val = s
  vm.gutterStyle.val = style
  vm.bumpSnapshot()

proc cycleGutterStyle*(vm: GutterServicesVM): GutterStyle =
  if vm.isNil: return gsRail
  let next = case vm.chromeSettings.val.gutter.style
             of gsRail: gsNested
             of gsNested: gsIdeFull
             of gsIdeFull: gsCompact
             of gsCompact: gsRail
  vm.setGutterStyle(next)
  next

proc setShowGitChanges*(vm: GutterServicesVM; show: bool) =
  if vm.isNil: return
  var s = vm.chromeSettings.val
  s.gutter.showGitChanges = show
  s.scrollbar.overviewRuler.showGitChanges = show
  vm.chromeSettings.val = s
  vm.bumpSnapshot()

proc setShowDiagnostics*(vm: GutterServicesVM; show: bool) =
  if vm.isNil: return
  var s = vm.chromeSettings.val
  s.gutter.showDiagnostics = show
  s.scrollbar.overviewRuler.showDiagnostics = show
  vm.chromeSettings.val = s
  vm.bumpSnapshot()

proc setFoldControlsMode*(vm: GutterServicesVM; mode: FoldControlsMode) =
  if vm.isNil: return
  var s = vm.chromeSettings.val
  s.gutter.showFoldControls = mode
  vm.chromeSettings.val = s
  vm.bumpSnapshot()

# ---------------------------------------------------------------------------
# Document Lifecycle, Edits, Cursor, Execution, Debug Marks (Non-Blocking)
# ---------------------------------------------------------------------------

proc openDocument*(vm: GutterServicesVM; filePath, uri, text: string;
                   nowMs: int64; baselineText = ""; hasBaseline = false) =
  if vm.isNil: return
  vm.filePath = filePath
  vm.uri = if uri.len > 0: uri else: "file://" & filePath
  vm.currentText = text
  vm.lineCount = max(1, splitDocumentLines(text).len)
  inc vm.documentVersion
  inc vm.suppressNotifyDepth
  vm.vcs.openDocument(filePath, text, nowMs, baselineText, hasBaseline)
  vm.lsp.openDocument(vm.uri, text, nowMs)
  vm.folding.openDocument(vm.uri, text, nowMs)
  dec vm.suppressNotifyDepth
  vm.bumpSnapshot()

proc applyEdit*(vm: GutterServicesVM; newText: string;
                editStartLine, oldEndLine, newEndLine: int;
                nowMs: int64) =
  ## Non-blocking live edit update across VCS, LSP, Folding, and debug marks.
  if vm.isNil: return
  inc vm.documentVersion
  vm.currentText = newText
  let startL = max(1, editStartLine)
  let oldEnd = max(startL, oldEndLine)
  let delta = newEndLine - oldEnd
  vm.lineCount = max(1, vm.lineCount + delta)

  # Keep breakpoints and tracepoints aligned across line insertions/deletions.
  if delta != 0:
    if vm.breakpoints.len > 0:
      var movedBp = initTable[int, GutterBreakpointEntry]()
      for ln, bp in vm.breakpoints:
        if ln < startL:
          movedBp[ln] = bp
        elif ln > oldEnd:
          let nl = max(1, ln + delta)
          var nbp = bp
          nbp.line1 = nl
          movedBp[nl] = nbp
        elif newEndLine >= startL:
          var nbp = bp
          nbp.line1 = startL
          movedBp[startL] = nbp
      vm.breakpoints = movedBp
    if vm.tracepoints.len > 0:
      var movedTp = initHashSet[int]()
      for ln in vm.tracepoints:
        if ln < startL:
          movedTp.incl(ln)
        elif ln > oldEnd:
          movedTp.incl(max(1, ln + delta))
        elif newEndLine >= startL:
          movedTp.incl(startL)
      vm.tracepoints = movedTp

  inc vm.suppressNotifyDepth
  vm.vcs.applyLiveEdit(newText, editStartLine, oldEndLine, newEndLine, nowMs)
  vm.lsp.applyLiveEdit(newText, editStartLine, oldEndLine, newEndLine, nowMs)
  vm.folding.applyLiveEdit(newText, editStartLine, oldEndLine, newEndLine, nowMs)
  dec vm.suppressNotifyDepth
  vm.bumpSnapshot()

proc setViewport*(vm: GutterServicesVM; firstLine1, lastLine1: int) =
  if vm.isNil: return
  let lo = max(1, firstLine1)
  let hi = max(lo, lastLine1)
  vm.viewportFirstLine = lo
  vm.viewportLastLine = hi
  vm.vcs.setViewport(lo, hi)

proc setCursorLine*(vm: GutterServicesVM; line1: int; nowMs: int64 = 0) =
  if vm.isNil: return
  let cl = clamp(line1, 1, max(1, vm.lineCount))
  if vm.cursorLine1 == cl: return
  vm.cursorLine1 = cl
  vm.lsp.setCursorLine(cl, nowMs)
  vm.bumpSnapshot()

proc setExecutionLine*(vm: GutterServicesVM; line1: int; inspectionLine1 = 0) =
  if vm.isNil: return
  if vm.executionLine1 == line1 and vm.inspectionLine1 == inspectionLine1:
    return
  vm.executionLine1 = line1
  vm.inspectionLine1 = inspectionLine1
  vm.bumpSnapshot()

proc setBreakpoint*(vm: GutterServicesVM; line1: int; enabled = true;
                    conditional = false; condition = "") =
  if vm.isNil or line1 < 1: return
  vm.breakpoints[line1] = GutterBreakpointEntry(
    line1: line1,
    enabled: enabled,
    conditional: conditional or condition.len > 0,
    condition: condition
  )
  vm.bumpSnapshot()

proc removeBreakpoint*(vm: GutterServicesVM; line1: int) =
  if vm.isNil: return
  if vm.breakpoints.hasKey(line1):
    vm.breakpoints.del(line1)
    vm.bumpSnapshot()

proc clearBreakpoints*(vm: GutterServicesVM) =
  if vm.isNil or vm.breakpoints.len == 0: return
  vm.breakpoints.clear()
  vm.bumpSnapshot()

proc setTracepoint*(vm: GutterServicesVM; line1: int; present = true) =
  if vm.isNil or line1 < 1: return
  if present:
    vm.tracepoints.incl(line1)
  else:
    vm.tracepoints.excl(line1)
  vm.bumpSnapshot()

proc clearTracepoints*(vm: GutterServicesVM) =
  if vm.isNil or vm.tracepoints.len == 0: return
  vm.tracepoints.clear()
  vm.bumpSnapshot()

proc setSearchMatches*(vm: GutterServicesVM; matchLines: openArray[int];
                       currentLine1 = 0) =
  if vm.isNil: return
  vm.searchMatchLines = @matchLines
  vm.currentSearchLine1 = currentLine1
  vm.bumpSnapshot()

proc tick*(vm: GutterServicesVM; nowMs: int64) =
  ## Non-blocking pump invoked by the UI frame loop / timer.
  if vm.isNil: return
  vm.vcs.poll(nowMs)
  vm.lsp.poll(nowMs)
  vm.folding.poll(vm.currentText, nowMs)

# ---------------------------------------------------------------------------
# Snapshot Projection (Viewport-bounded, O(visibleLines), < 0.1 ms)
# ---------------------------------------------------------------------------

proc debugGlyphAt*(vm: GutterServicesVM; line1: int): DebugGlyphKind =
  if vm.isNil or line1 < 1 or (vm.breakpoints.len == 0 and vm.tracepoints.len == 0):
    return dgkNone
  let hasBp = vm.breakpoints.len > 0 and vm.breakpoints.hasKey(line1)
  let hasTp = vm.tracepoints.len > 0 and line1 in vm.tracepoints
  if hasBp:
    let bp = vm.breakpoints[line1]
    if not bp.enabled:
      return dgkBreakpointDisabled
    if hasTp:
      return dgkBreakpointTracepoint
    if bp.conditional:
      return dgkBreakpointConditional
    return dgkBreakpoint
  if hasTp:
    return dgkTracepoint
  dgkNone

func glyphMarginClassOf*(kind: DebugGlyphKind; execActive = false;
                         nested = false): string =
  ## Canonical CSS glyph-margin class string for `SharedEditor` and `Monaco`.
  result = case kind
    of dgkNone: ""
    of dgkBreakpoint: "gutter-glyph-breakpoint"
    of dgkBreakpointConditional: "gutter-glyph-breakpoint gutter-glyph-conditional"
    of dgkBreakpointDisabled: "gutter-glyph-breakpoint-disabled"
    of dgkTracepoint: "gutter-glyph-tracepoint"
    of dgkBreakpointTracepoint: "gutter-glyph-breakpoint-tracepoint"
  if execActive and nested:
    if result.len > 0: result.add " ct-glyph-exec-active"
    else: result = "ct-glyph-exec-active"

proc collectOverviewMarkers*(vm: GutterServicesVM): seq[OverviewMarker] =
  ## Unified overview-ruler markers from all gutter services and debug state.
  if vm.isNil: return @[]
  let nLines = max(1, vm.lineCount)
  let chrome = vm.chromeSettings.val

  if chrome.gutter.showGitChanges:
    vm.vcs.ensureLineMarks()
    for line1, om in vm.vcs.lineMarks:
      if om in {omGitAdded, omGitModified, omGitDeleted}:
        result.add OverviewMarker(line1: clamp(line1, 1, nLines), kind: om)

  if chrome.gutter.showDiagnostics:
    for line1, dk in vm.lsp.lineMarks:
      if dk != gdkNone:
        let om = dk.toOverviewMarkerKind
        let tip = vm.lsp.tooltipAt(line1)
        result.add OverviewMarker(
          line1: clamp(line1, 1, nLines),
          kind: om,
          tooltip: if tip.len > 0: "Line " & $line1 & ": " & tip
                   else: defaultTooltip(om, line1)
        )

  for line1, bp in vm.breakpoints:
    let om = if bp.enabled: omBreakpoint else: omBreakpointDisabled
    let tip = if bp.condition.len > 0: "Line " & $line1 & ": Breakpoint (" & bp.condition & ")"
              else: defaultTooltip(om, line1)
    result.add OverviewMarker(line1: clamp(line1, 1, nLines), kind: om, tooltip: tip)

  for line1 in vm.tracepoints:
    if not vm.breakpoints.hasKey(line1):
      result.add OverviewMarker(line1: clamp(line1, 1, nLines), kind: omTracepoint)

  if vm.executionLine1 >= 1:
    result.add OverviewMarker(
      line1: clamp(vm.executionLine1, 1, nLines),
      kind: omExecutionLine
    )

  for ln in vm.searchMatchLines:
    let isCurr = ln == vm.currentSearchLine1 and vm.currentSearchLine1 >= 1
    result.add OverviewMarker(
      line1: clamp(ln, 1, nLines),
      kind: if isCurr: omCurrentSearchMatch else: omSearchMatch
    )

  if vm.cursorLine1 >= 1:
    result.add OverviewMarker(
      line1: clamp(vm.cursorLine1, 1, nLines),
      kind: omCursor
    )

proc viewportSnapshot*(vm: GutterServicesVM;
                       firstLine1 = 0; lastLine1 = 0): GutterSnapshot =
  ## Produce a complete, immutable, viewport-bounded gutter snapshot in
  ## O(visibleLines) time for any front-end (Desktop/Web, GPUI, TUI).
  if vm.isNil: return
  let chrome = vm.chromeSettings.val
  let nLines = max(1, vm.lineCount)
  let lo = clamp(if firstLine1 > 0: firstLine1 else: vm.viewportFirstLine, 1, nLines)
  let hi = clamp(if lastLine1 > 0: lastLine1 else: vm.viewportLastLine, lo, nLines)

  result.filePath = vm.filePath
  result.uri = vm.uri
  result.documentVersion = vm.documentVersion
  result.snapshotVersion = vm.snapshotVersion.val
  result.style = chrome.gutter.style
  result.showGitChanges = chrome.gutter.showGitChanges
  result.showDiagnostics = chrome.gutter.showDiagnostics
  result.showFoldControls = chrome.gutter.showFoldControls
  result.highlightActiveLineNumber = chrome.gutter.highlightActiveLineNumber
  result.lineCount = nLines
  result.firstLine1 = lo
  result.lastLine1 = hi
  result.errorCount = vm.lsp.errorCount
  result.warningCount = vm.lsp.warningCount
  result.infoCount = vm.lsp.infoCount
  result.hintCount = vm.lsp.hintCount
  result.quickFixCount = vm.lsp.quickFixCount
  result.vcsChangedLineCount = vm.vcs.changedLineCount()
  result.vcsDegradedReason = vm.vcs.degradedReason
  result.lspDegradedReason = vm.lsp.degradedReason
  result.lspServerStatus = vm.lsp.serverStatus

  let checkDiag = chrome.gutter.showDiagnostics and vm.lsp.lineMarks.len > 0
  let checkQf = chrome.gutter.showDiagnostics and vm.lsp.quickFixLines.len > 0
  let checkVcs = chrome.gutter.showGitChanges and vm.vcs.hunks.len > 0
  let checkFold = chrome.gutter.showFoldControls != fcmNever and vm.folding.rangeByHead.len > 0
  let checkDebug = vm.breakpoints.len > 0 or vm.tracepoints.len > 0
  let execLine = vm.executionLine1
  let inspLine = vm.inspectionLine1
  let curLine = vm.cursorLine1

  # Pre-size viewport lookup tables in O(hunks) to avoid repeated hash-table
  # growth/rehashes on JS and C hot paths.
  var hunkIdx = 0
  let hunkLen = vm.vcs.hunks.len
  if checkVcs:
    var vcsCap = 0
    while hunkIdx < hunkLen and vm.vcs.hunks[hunkIdx].endLine < lo:
      inc hunkIdx
    var scanIdx = hunkIdx
    while scanIdx < hunkLen and vm.vcs.hunks[scanIdx].startLine <= hi:
      let h = vm.vcs.hunks[scanIdx]
      let a = max(lo, h.startLine)
      let b = min(hi, h.endLine)
      if b >= a:
        vcsCap += (b - a + 1)
      inc scanIdx
    if vcsCap > 0:
      result.vcsLines = initTable[int, OverviewMarkerKind](max(8, vcsCap * 2))
  if checkDiag:
    result.diagnosticLines = initTable[int, GutterDiagnosticKind](
      max(8, min(hi - lo + 1, vm.lsp.lineMarks.len) * 2))

  let count = hi - lo + 1
  result.lines = newSeqOfCap[GutterLineSnapshot](count)
  for ln in lo .. hi:
    let diag = if checkDiag: vm.lsp.lineMarks.getOrDefault(ln, gdkNone)
               else: gdkNone
    var vcs = vlcNone
    if checkVcs:
      while hunkIdx < hunkLen and vm.vcs.hunks[hunkIdx].endLine < ln:
        inc hunkIdx
      if hunkIdx < hunkLen:
        let h = vm.vcs.hunks[hunkIdx]
        if ln >= h.startLine and ln <= h.endLine:
          vcs = h.kind
    if vcs != vlcNone:
      result.vcsLines[ln] = vcs.toOverviewMarkerKind
    if diag != gdkNone:
      result.diagnosticLines[ln] = diag
    let qf = checkQf and (ln in vm.lsp.quickFixLines)
    let foldState = if checkFold: vm.folding.foldStateAt(ln) else: gfsNone
    result.lines.add GutterLineSnapshot(
      line1: ln,
      debugGlyph: if checkDebug: vm.debugGlyphAt(ln) else: dgkNone,
      isExecutionLine: execLine >= 1 and ln == execLine,
      isInspectionLine: inspLine >= 1 and ln == inspLine,
      isCursorLine: ln == curLine,
      vcsChange: vcs,
      diagnostic: diag,
      hasQuickFix: qf,
      diagnosticTooltip: if diag != gdkNone or qf: vm.lsp.tooltipAt(ln) else: "",
      foldState: foldState,
      foldEndLine1: if foldState != gfsNone: vm.folding.foldEndLineAt(ln) else: 0
    )

proc overviewTicks*(vm: GutterServicesVM; viewportHeightPx: int;
                    trackWidthPx = DefaultOverviewTrackPx): seq[ProjectedOverviewTick] =
  if vm.isNil: return @[]
  projectOverviewRuler(
    vm.collectOverviewMarkers(),
    max(1, vm.lineCount),
    viewportHeightPx,
    vm.chromeSettings.val.scrollbar.overviewRuler,
    trackWidthPx
  )
