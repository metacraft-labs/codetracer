## test_editor_chrome_settings.nim — pure unit tests for editor gutter,
## scrollbar overview ruler, and cross-frontend status bar configuration,
## projection, and priority-based truncation.
##
## No mocks: tests real YAML parsing against `default_config.yaml`, real
## proportional projection math, real `status_bar_vm` truncation, and real
## `isonim_status_view` DOM rendering through `MockRenderer`.
##
## C and JavaScript backends.

import std/[strutils, tables, unittest]

import isonim/testing/mock_dom

import ../../viewmodels/editor_chrome_settings
import ../../viewmodels/status_bar_vm
import ../../views/isonim_status_view

proc cls(n: MockNode): string = n.attributes.getOrDefault("class")

proc byClass(n: MockNode; c: string; into: var seq[MockNode]) =
  if n.kind == mnkElement and c in n.cls.splitWhitespace: into.add n
  for ch in n.children: byClass(ch, c, into)

proc byClass(n: MockNode; c: string): seq[MockNode] = byClass(n, c, result)

suite "editor chrome configuration parsing":
  test "missing editor block yields defaults with no problems":
    let (s, probs) = editorChromeSettingsOfConfigText("theme: default_dark\n")
    check probs.len == 0
    check s == DefaultEditorChromeSettings
    check s.scrollbar.visibility == svAuto
    check s.scrollbar.overviewRuler.enabled
    check s.scrollbar.overviewRuler.lanes == 3
    check s.gutter.showGitChanges
    check s.gutter.showFoldControls == fcmMouseover
    check s.gutter.highlightActiveLineNumber
    check s.statusBar.visible
    check not s.statusBar.compact
    check s.lowLevel.demangleNimIdentifiers

  test "shipped default_config.yaml parses cleanly and matches defaults":
    const shipped = staticRead("../../../../config/default_config.yaml")
    let (s, probs) = editorChromeSettingsOfConfigText(shipped)
    check probs.len == 0
    check s == DefaultEditorChromeSettings

  test "nested YAML overrides every scrollbar, gutter, and statusBar option":
    let yaml = """
theme: default_dark
editor:
  wordWrap: on
  scrollbar:
    visibility: hover
    overviewRuler:
      enabled: true
      lanes: unified
      showDiagnostics: false
      showGitChanges: true
      showExecutionLine: false
      showBreakpoints: false
      showSearchMatches: true
      showCursor: false
  gutter:
    showGitChanges: false
    showFoldControls: always
    highlightActiveLineNumber: false
  statusBar:
    visible: false
    compact: true
    showDiagnostics: false
    showCursorPosition: false
    showDebugPosition: false
    showGitBranch: false
    showLanguage: false
    showEncoding: false
    showIndentation: false
    showLineEndings: false
    showWordWrap: false
    showKeymapMode: false
  lowLevel:
    demangleNimIdentifiers: false
build:
  autoReveal: true
"""
    let (s, probs) = editorChromeSettingsOfConfigText(yaml)
    check probs.len == 0
    check s.scrollbar.visibility == svHover
    check s.scrollbar.overviewRuler.enabled
    check s.scrollbar.overviewRuler.lanes == 1
    check not s.scrollbar.overviewRuler.showDiagnostics
    check s.scrollbar.overviewRuler.showGitChanges
    check not s.scrollbar.overviewRuler.showExecutionLine
    check not s.scrollbar.overviewRuler.showBreakpoints
    check s.scrollbar.overviewRuler.showSearchMatches
    check not s.scrollbar.overviewRuler.showCursor
    check not s.gutter.showGitChanges
    check s.gutter.showFoldControls == fcmAlways
    check not s.gutter.highlightActiveLineNumber
    check not s.statusBar.visible
    check s.statusBar.compact
    check not s.statusBar.showDiagnostics
    check not s.statusBar.showCursorPosition
    check not s.statusBar.showDebugPosition
    check not s.statusBar.showGitBranch
    check not s.statusBar.showLanguage
    check not s.statusBar.showEncoding
    check not s.statusBar.showIndentation
    check not s.statusBar.showLineEndings
    check not s.statusBar.showWordWrap
    check not s.statusBar.showKeymapMode
    check not s.lowLevel.demangleNimIdentifiers

  test "dotted keys under editor and lane aliases are accepted":
    let yaml = """
editor:
  scrollbar.visibility: never
  scrollbar.overviewRuler.lanes: two-lane
  gutter.showFoldControls: never
  statusBar.compact: true
  lowLevel.demangleNimIdentifiers: false
"""
    let (s, probs) = editorChromeSettingsOfConfigText(yaml)
    check probs.len == 0
    check s.scrollbar.visibility == svNever
    check s.scrollbar.overviewRuler.lanes == 2
    check s.gutter.showFoldControls == fcmNever
    check s.statusBar.compact
    check not s.lowLevel.demangleNimIdentifiers

  test "invalid values are reported by name and leave defaults intact":
    let yaml = """
editor:
  scrollbar:
    visibility: blinking
    overviewRuler:
      lanes: 9
      showDiagnostics: maybe
  gutter:
    showFoldControls: sometimes
  statusBar:
    compact: huge
  lowLevel:
    demangleNimIdentifiers: sometimes
"""
    let (s, probs) = editorChromeSettingsOfConfigText(yaml)
    check s == DefaultEditorChromeSettings
    check probs.len == 6
    check "blinking" in probs[0]
    check "9" in probs[1]
    check "maybe" in probs[2]
    check "sometimes" in probs[3]
    check "huge" in probs[4]
    check "demangleNimIdentifiers" in probs[5]

  test "gutter.style and gutter.showDiagnostics parse all 4 styles and reject unknown values":
    check DefaultGutterConfig.style == gsRail
    check DefaultGutterConfig.showDiagnostics
    for (word, expected) in [
      ("rail", gsRail), ("left-rail", gsRail),
      ("nested", gsNested), ("centered", gsNested),
      ("ide-full", gsIdeFull), ("full", gsIdeFull),
      ("compact", gsCompact), ("slim", gsCompact),
    ]:
      let (s, probs) = editorChromeSettingsOfConfigText(
        "editor:\n  gutter:\n    style: " & word & "\n    showDiagnostics: false\n")
      check probs.len == 0
      check s.gutter.style == expected
      check not s.gutter.showDiagnostics
    let (bad, badProbs) = editorChromeSettingsOfConfigText(
      "editor:\n  gutter:\n    style: neon-rainbow\n")
    check bad.gutter.style == gsRail
    check badProbs.len == 1
    check "neon-rainbow" in badProbs[0]

suite "overview ruler lane assignment & proportional projection":
  test "3-lane assignment separates git, debug/search, and diagnostics/cursor":
    check laneOf(omGitAdded, 3) == 0
    check laneOf(omGitModified, 3) == 0
    check laneOf(omGitDeleted, 3) == 0
    check laneOf(omSearchMatch, 3) == 1
    check laneOf(omCurrentSearchMatch, 3) == 1
    check laneOf(omBreakpoint, 3) == 1
    check laneOf(omExecutionLine, 3) == 1
    check laneOf(omError, 3) == 2
    check laneOf(omWarning, 3) == 2
    check laneOf(omInfo, 3) == 2
    check laneOf(omCursor, 3) == 2
    # Unified collapses all kinds into lane 0.
    for kind in OverviewMarkerKind:
      check laneOf(kind, 1) == 0

  test "lane geometries partition the 10px track without overlap":
    let l0 = laneGeometry(0, 3, 10)
    let l1 = laneGeometry(1, 3, 10)
    let l2 = laneGeometry(2, 3, 10)
    check l0.leftPx == 1.0 and l0.widthPx == 2.0
    check l1.leftPx == 4.0 and l1.widthPx == 2.0
    check l2.leftPx == 7.0 and l2.widthPx == 2.0
    check l0.leftPx + l0.widthPx < l1.leftPx
    check l1.leftPx + l1.widthPx < l2.leftPx
    check l2.leftPx + l2.widthPx <= 10.0
    let unified = laneGeometry(0, 1, 10)
    check unified.leftPx == 2.0 and unified.widthPx == 6.0

  test "toggles filter each marker category independently":
    let markers = @[
      OverviewMarker(line1: 5, kind: omError, tooltip: "boom"),
      OverviewMarker(line1: 15, kind: omWarning),
      OverviewMarker(line1: 25, kind: omGitAdded),
      OverviewMarker(line1: 35, kind: omExecutionLine),
      OverviewMarker(line1: 45, kind: omBreakpoint),
      OverviewMarker(line1: 55, kind: omSearchMatch),
      OverviewMarker(line1: 65, kind: omCursor)
    ]
    let all = projectOverviewRuler(markers, 100, 400, DefaultOverviewRulerConfig)
    check all.len == 7

    var disabled = DefaultOverviewRulerConfig
    disabled.enabled = false
    check projectOverviewRuler(markers, 100, 400, disabled).len == 0

    var noDiag = DefaultOverviewRulerConfig
    noDiag.showDiagnostics = false
    let ticksNoDiag = projectOverviewRuler(markers, 100, 400, noDiag)
    check ticksNoDiag.len == 5
    for t in ticksNoDiag:
      check t.kind notin {omError, omWarning, omInfo}

    var noGit = DefaultOverviewRulerConfig
    noGit.showGitChanges = false
    check projectOverviewRuler(markers, 100, 400, noGit).len == 6

    var noExec = DefaultOverviewRulerConfig
    noExec.showExecutionLine = false
    check projectOverviewRuler(markers, 100, 400, noExec).len == 6

    var noBp = DefaultOverviewRulerConfig
    noBp.showBreakpoints = false
    check projectOverviewRuler(markers, 100, 400, noBp).len == 6

    var noSearch = DefaultOverviewRulerConfig
    noSearch.showSearchMatches = false
    check projectOverviewRuler(markers, 100, 400, noSearch).len == 6

    var noCursor = DefaultOverviewRulerConfig
    noCursor.showCursor = false
    check projectOverviewRuler(markers, 100, 400, noCursor).len == 6

  test "co-located markers coalesce by priority and bound large-file DOM cost":
    let sameSpot = @[
      OverviewMarker(line1: 10, kind: omCursor),
      OverviewMarker(line1: 10, kind: omInfo),
      OverviewMarker(line1: 10, kind: omWarning),
      OverviewMarker(line1: 10, kind: omError, tooltip: "Line 10: syntax error")
    ]
    let ticks = projectOverviewRuler(sameSpot, 100, 200, DefaultOverviewRulerConfig)
    check ticks.len == 1
    check ticks[0].kind == omError
    check ticks[0].tooltip == "Line 10: syntax error"

    # Huge file: 20,000 search matches coalesce to <= viewportHeight / bucketPx.
    var many: seq[OverviewMarker] = @[]
    for i in 1 .. 20_000:
      many.add OverviewMarker(line1: i, kind: omSearchMatch)
    let bounded = projectOverviewRuler(many, 20_000, 400, DefaultOverviewRulerConfig)
    check bounded.len > 0 and bounded.len <= 200

  test "lineForOverviewY maps click coordinates proportionally":
    check lineForOverviewY(0.0, 100, 400) == 1
    check lineForOverviewY(200.0, 100, 400) == 51
    check lineForOverviewY(400.0, 100, 400) == 100
    check lineForOverviewY(-10.0, 100, 400) == 1

suite "cross-frontend status bar ViewModel":
  let sampleInputs = StatusBarInputs(
    productMode: "DEBUG",
    keymapMode: "NORMAL",
    readOnly: true,
    gitBranch: "feat/editor-gutter-statusbar-overview-ruler",
    gitDirty: true,
    errorCount: 2,
    warningCount: 3,
    debugPositionLabel: "Step 42 / 128",
    busyOperation: "stable: next",
    cursorLine: 18,
    cursorCol: 9,
    selectionChars: 12,
    cursorCount: 1,
    wordWrapActive: true,
    insertSpaces: true,
    tabSize: 4,
    encoding: "UTF-8",
    lineEndings: "LF",
    language: "Nim",
    buildLabel: "Build: ok",
    buildSeverity: ssSuccess,
    certificateLabel: "Certified",
    disconnected: false
  )

  test "projects left and right zones with canonical formatting":
    let proj = projectStatusBar(sampleInputs, DefaultStatusBarConfig)
    check proj.visible
    check not proj.compact
    check proj.left.len == 5
    check proj.left[0].kind == ssMode and proj.left[0].text == "DEBUG · NORMAL · RO"
    check proj.left[1].kind == ssGitBranch and proj.left[1].text.endsWith("…*")
    check proj.left[2].kind == ssDiagnostics and proj.left[2].text == "E:2 W:3"
    check proj.left[2].severity == ssError and proj.left[2].tabular
    check proj.left[3].kind == ssDebugPosition and proj.left[3].text == "Step 42 / 128"
    check proj.left[4].kind == ssTaskActivity and proj.left[4].text == "stable: next"
    check proj.right[0].kind == ssCursorPosition and proj.right[0].text == "Ln 18, Col 9 (12 sel)"
    check proj.right[1].kind == ssWordWrap and proj.right[1].text == "Wrap"
    check proj.right[2].kind == ssIndentation and proj.right[2].text == "Spaces: 4"
    check proj.right[3].kind == ssEncoding and proj.right[3].text == "UTF-8"
    check proj.right[4].kind == ssLineEndings and proj.right[4].text == "LF"
    check proj.right[5].kind == ssLanguage and proj.right[5].text == "Nim"

  test "multi-cursor count supersedes selection length":
    check formatCursorLabel(5, 1, selectionChars = 4, cursorCount = 3) ==
      "Ln 5, Col 1 (3 cursors)"

  test "visibility and segment toggles filter projected items":
    var hiddenCfg = DefaultStatusBarConfig
    hiddenCfg.visible = false
    let hidden = projectStatusBar(sampleInputs, hiddenCfg)
    check not hidden.visible and hidden.left.len == 0 and hidden.right.len == 0

    var minimalCfg = DefaultStatusBarConfig
    minimalCfg.compact = true
    minimalCfg.showGitBranch = false
    minimalCfg.showIndentation = false
    minimalCfg.showLineEndings = false
    minimalCfg.showEncoding = false
    minimalCfg.showWordWrap = false
    let minimal = projectStatusBar(sampleInputs, minimalCfg)
    check minimal.compact
    for s in minimal.left:
      check s.kind != ssGitBranch
    for s in minimal.right:
      check s.kind notin {ssIndentation, ssLineEndings, ssEncoding, ssWordWrap}

  test "narrow-viewport fitting sheds lowest priority first and keeps critical facts":
    let full = projectStatusBar(sampleInputs, DefaultStatusBarConfig)
    let fitted = fitStatusBarSegments(full, maxCells = 65)
    var hasMode = false
    var hasDiag = false
    var hasCursor = false
    var hasEol = false
    for s in fitted.left:
      if s.kind == ssMode: hasMode = true
      if s.kind == ssDiagnostics: hasDiag = true
    for s in fitted.right:
      if s.kind == ssCursorPosition: hasCursor = true
      if s.kind == ssLineEndings: hasEol = true
    check hasMode and hasDiag and hasCursor
    check not hasEol

  test "isonim_status_view renders compact/hidden classes and new segments":
    let r = MockRenderer()
    let model = StatusShellModel(base: StatusBaseModel(
      language: "Nim",
      encoding: "UTF-8",
      editorCursorLine: 12,
      editorCursorCol: 4,
      compactStatusBar: true,
      modeLabel: "DEBUG · RO",
      diagnosticsLabel: "E:1 W:2",
      diagnosticsSeverity: "error",
      diagnosticsTitle: "1 errors, 2 warnings",
      indentationLabel: "Spaces: 4",
      lineEndingsLabel: "LF",
      wordWrapLabel: "Wrap"
    ))
    let root = renderStatusShell[MockRenderer, MockNode](r, model)
    check "ct-status-hidden" notin root.cls.splitWhitespace
    check byClass(root, "ct-status-compact").len == 1
    check byClass(root, "status-mode-pill")[0].textContent == "DEBUG · RO"
    check byClass(root, "status-diagnostics")[0].textContent == "E:1 W:2"
    check byClass(root, "status-indentation")[0].textContent == "Spaces: 4"
    check byClass(root, "status-line-endings")[0].textContent == "LF"
    check byClass(root, "status-word-wrap")[0].textContent == "Wrap"

    var hiddenModel = model
    hiddenModel.base.hideStatusBar = true
    let hiddenRoot = renderStatusShell[MockRenderer, MockNode](r, hiddenModel)
    check "ct-status-hidden" in hiddenRoot.cls.splitWhitespace
    check statusStructureSignature(model) != statusStructureSignature(hiddenModel)
