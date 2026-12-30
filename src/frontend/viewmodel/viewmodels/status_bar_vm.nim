## viewmodels/status_bar_vm.nim — unified cross-frontend Status Bar ViewModel.
##
## One pure projection for Web/Electron, GPUI, zgui, and TUI:
##   * Three explicit zones (`szLeft`, `szCenter`, `szRight`).
##   * Canonical formatting (`Ln X, Col Y`, selection/cursor counts, diagnostics,
##     indentation, encoding, line endings, word wrap, git branch, debug/replay
##     state, active product & keymap mode).
##   * User configuration filtering via `StatusBarConfig` (`editor.statusBar.*`).
##   * Deterministic priority-based truncation (`fitStatusBarSegments`) so
##     narrow windows and 80-column terminals shed low-priority buffer facts
##     first while preserving critical session, diagnostics, and cursor readouts.
##
## Pure: no DOM, no clock, no filesystem. C and JavaScript backends.

import std/strutils

import ./editor_chrome_settings

export editor_chrome_settings.StatusBarConfig,
       editor_chrome_settings.DefaultStatusBarConfig

type
  StatusZone* = enum
    szLeft = "left"
    szCenter = "center"
    szRight = "right"

  StatusSegmentKind* = enum
    ssMode = "mode"
    ssGitBranch = "git-branch"
    ssDiagnostics = "diagnostics"
    ssDebugPosition = "debug-position"
    ssTaskActivity = "task-activity"
    ssCursorPosition = "cursor-position"
    ssWordWrap = "word-wrap"
    ssIndentation = "indentation"
    ssEncoding = "encoding"
    ssLineEndings = "line-endings"
    ssLanguage = "language"
    ssBuild = "build"
    ssCertificate = "certificate"
    ssPlugins = "plugins"
    ssBuildIdentity = "build-identity"
    ssConnection = "connection"

  StatusSeverity* = enum
    ssNeutral = "neutral"
    ssInfo = "info"
    ssSuccess = "success"
    ssWarning = "warning"
    ssError = "error"

  StatusBarSegment* = object
    kind*: StatusSegmentKind
    zone*: StatusZone
    text*: string
    title*: string
    priority*: int
      ## Higher priority survives narrow-viewport truncation.
      ## `>= 90` is critical (mode, connection warning, active task,
      ## diagnostics, cursor position).
    severity*: StatusSeverity
    action*: string
      ## Optional semantic operation id when clicked (e.g. "problems.focus",
      ## "editor.goto-line", "editor.toggle-word-wrap", "build.reveal").
    tabular*: bool
      ## Whether numeric alignment (`tabular-nums`) should be applied.

  StatusBarInputs* = object
    productMode*: string
      ## e.g. "DEBUG" or "EDIT"
    keymapMode*: string
      ## e.g. "CUA", "NORMAL", "INSERT", "VISUAL", "EMACS"
    readOnly*: bool
    gitBranch*: string
    gitDirty*: bool
    errorCount*: int
    warningCount*: int
    debugPositionLabel*: string
      ## e.g. "Step 42", "Step 42 / 128", or "" when not debugging
    debugFinished*: bool
    busyOperation*: string
      ## Non-empty while a move/build/indexing task is active.
    cursorLine*: int
      ## 1-based; 0 when no editor cursor is active.
    cursorCol*: int
      ## 1-based; 0 when unknown.
    selectionChars*: int
      ## Number of selected characters in primary/combined selection.
    cursorCount*: int
      ## Total carets (<= 1 for single cursor).
    wordWrapActive*: bool
    insertSpaces*: bool
    tabSize*: int
      ## <= 0 omits indentation segment.
    encoding*: string
    lineEndings*: string
      ## e.g. "LF" or "CRLF"
    language*: string
    buildLabel*: string
    buildSeverity*: StatusSeverity
    certificateLabel*: string
    certificateTitle*: string
    pluginsLabel*: string
    pluginsTitle*: string
    buildIdentity*: string
    buildIdentityTitle*: string
    disconnected*: bool
    disconnectedTitle*: string

  StatusBarProjection* = object
    visible*: bool
    compact*: bool
    left*: seq[StatusBarSegment]
    center*: seq[StatusBarSegment]
    right*: seq[StatusBarSegment]

const
  CriticalPriorityFloor* = 90
  MaxGitBranchCells* = 24

func formatModeLabel*(productMode, keymapMode: string; readOnly = false): string =
  var parts: seq[string] = @[]
  let pm = productMode.strip
  let km = keymapMode.strip
  if pm.len > 0: parts.add pm
  if km.len > 0 and km != pm: parts.add km
  if readOnly: parts.add "RO"
  parts.join(" · ")

func formatCursorLabel*(line, col: int; selectionChars = 0; cursorCount = 1): string =
  if line <= 0:
    return ""
  result = "Ln " & $line & ", Col " & $max(1, col)
  if cursorCount > 1:
    result.add " (" & $cursorCount & " cursors)"
  elif selectionChars > 0:
    result.add " (" & $selectionChars & " sel)"

func formatDiagnosticsLabel*(errors, warnings: int): string =
  if errors <= 0 and warnings <= 0:
    return ""
  var parts: seq[string] = @[]
  if errors > 0: parts.add "E:" & $errors
  if warnings > 0: parts.add "W:" & $warnings
  parts.join(" ")

func formatIndentationLabel*(insertSpaces: bool; tabSize: int): string =
  if tabSize <= 0:
    return ""
  if insertSpaces: "Spaces: " & $tabSize
  else: "Tabs: " & $tabSize

func formatGitBranchLabel*(branch: string; dirty: bool; maxCells = 0): string =
  let b = branch.strip
  if b.len == 0:
    return ""
  let suffix = if dirty: "*" else: ""
  if maxCells > 2 and b.len + suffix.len > maxCells:
    let keep = max(1, maxCells - suffix.len - 1)
    return b[0 ..< keep] & "…" & suffix
  b & suffix

func projectStatusBar*(inputs: StatusBarInputs;
                       cfg: StatusBarConfig = DefaultStatusBarConfig): StatusBarProjection =
  ## Build the canonical ordered status-bar segments for all front-ends.
  result.visible = cfg.visible
  result.compact = cfg.compact
  if not cfg.visible:
    return

  # ---- Left zone: session, mode, VCS & health ----
  if cfg.showKeymapMode:
    let modeText = formatModeLabel(inputs.productMode, inputs.keymapMode, inputs.readOnly)
    if modeText.len > 0:
      result.left.add StatusBarSegment(
        kind: ssMode, zone: szLeft, text: modeText,
        title: "Active mode: " & modeText,
        priority: 100, severity: ssNeutral, tabular: false)

  if cfg.showGitBranch:
    let branchText = formatGitBranchLabel(inputs.gitBranch, inputs.gitDirty, MaxGitBranchCells)
    if branchText.len > 0:
      let tip = "Git branch: " & inputs.gitBranch &
                (if inputs.gitDirty: " (uncommitted changes)" else: "")
      result.left.add StatusBarSegment(
        kind: ssGitBranch, zone: szLeft, text: branchText, title: tip,
        priority: 70,
        severity: if inputs.gitDirty: ssInfo else: ssNeutral,
        action: "vcs.focus", tabular: false)

  if cfg.showDiagnostics:
    let diagText = formatDiagnosticsLabel(inputs.errorCount, inputs.warningCount)
    if diagText.len > 0:
      let sev = if inputs.errorCount > 0: ssError else: ssWarning
      let tip = $inputs.errorCount & " errors, " & $inputs.warningCount & " warnings"
      result.left.add StatusBarSegment(
        kind: ssDiagnostics, zone: szLeft, text: diagText, title: tip,
        priority: 90, severity: sev, action: "problems.focus", tabular: true)

  if cfg.showDebugPosition:
    let dbgText =
      if inputs.debugFinished: "Finished"
      elif inputs.debugPositionLabel.strip.len > 0: inputs.debugPositionLabel.strip
      else: ""
    if dbgText.len > 0:
      result.left.add StatusBarSegment(
        kind: ssDebugPosition, zone: szLeft, text: dbgText,
        title: "Replay position: " & dbgText,
        priority: 85, severity: ssNeutral, tabular: true)

  if inputs.busyOperation.strip.len > 0:
    let op = inputs.busyOperation.strip
    result.left.add StatusBarSegment(
      kind: ssTaskActivity, zone: szLeft, text: op,
      title: "Active operation: " & op,
      priority: 95, severity: ssSuccess, tabular: false)

  # ---- Right zone: buffer facts & repository attestation ----
  if cfg.showCursorPosition:
    let cursorText = formatCursorLabel(inputs.cursorLine, inputs.cursorCol,
                                       inputs.selectionChars, inputs.cursorCount)
    if cursorText.len > 0:
      result.right.add StatusBarSegment(
        kind: ssCursorPosition, zone: szRight, text: cursorText,
        title: "Go to Line/Column (" & cursorText & ")",
        priority: 92, severity: ssNeutral, action: "editor.goto-line",
        tabular: true)

  if cfg.showWordWrap and inputs.wordWrapActive:
    result.right.add StatusBarSegment(
      kind: ssWordWrap, zone: szRight, text: "Wrap",
      title: "Word Wrap is enabled (click to toggle)",
      priority: 55, severity: ssNeutral, action: "editor.toggle-word-wrap",
      tabular: false)

  if cfg.showIndentation:
    let indentText = formatIndentationLabel(inputs.insertSpaces, inputs.tabSize)
    if indentText.len > 0:
      result.right.add StatusBarSegment(
        kind: ssIndentation, zone: szRight, text: indentText,
        title: "Indentation: " & indentText,
        priority: 50, severity: ssNeutral, tabular: true)

  if cfg.showEncoding and inputs.encoding.strip.len > 0 and inputs.encoding.strip != "_":
    let enc = inputs.encoding.strip
    result.right.add StatusBarSegment(
      kind: ssEncoding, zone: szRight, text: enc,
      title: "File encoding: " & enc,
      priority: 40, severity: ssNeutral, tabular: false)

  if cfg.showLineEndings and inputs.lineEndings.strip.len > 0:
    let eol = inputs.lineEndings.strip
    result.right.add StatusBarSegment(
      kind: ssLineEndings, zone: szRight, text: eol,
      title: "End of line sequence: " & eol,
      priority: 35, severity: ssNeutral, tabular: false)

  if cfg.showLanguage and inputs.language.strip.len > 0 and inputs.language.strip != "_":
    let lang = inputs.language.strip
    result.right.add StatusBarSegment(
      kind: ssLanguage, zone: szRight, text: lang,
      title: "Language: " & lang,
      priority: 65, severity: ssNeutral, tabular: false)

  if inputs.buildLabel.strip.len > 0:
    result.right.add StatusBarSegment(
      kind: ssBuild, zone: szRight, text: inputs.buildLabel.strip,
      title: inputs.buildLabel.strip,
      priority: 80, severity: inputs.buildSeverity, action: "build.reveal",
      tabular: false)

  if inputs.certificateLabel.strip.len > 0:
    result.right.add StatusBarSegment(
      kind: ssCertificate, zone: szRight, text: inputs.certificateLabel.strip,
      title: if inputs.certificateTitle.len > 0: inputs.certificateTitle
             else: inputs.certificateLabel.strip,
      priority: 75, severity: ssNeutral, action: "certificate.toggle",
      tabular: false)

  if inputs.pluginsLabel.strip.len > 0:
    result.right.add StatusBarSegment(
      kind: ssPlugins, zone: szRight, text: inputs.pluginsLabel.strip,
      title: if inputs.pluginsTitle.len > 0: inputs.pluginsTitle
             else: inputs.pluginsLabel.strip,
      priority: 45, severity: ssNeutral, tabular: false)

  if inputs.buildIdentity.strip.len > 0:
    result.right.add StatusBarSegment(
      kind: ssBuildIdentity, zone: szRight, text: inputs.buildIdentity.strip,
      title: if inputs.buildIdentityTitle.len > 0: inputs.buildIdentityTitle
             else: inputs.buildIdentity.strip,
      priority: 30, severity: ssNeutral, tabular: true)

  if inputs.disconnected:
    result.right.add StatusBarSegment(
      kind: ssConnection, zone: szRight, text: "Disconnected",
      title: if inputs.disconnectedTitle.len > 0: inputs.disconnectedTitle
             else: "Disconnected from backend",
      priority: 100, severity: ssWarning, tabular: false)

func totalCells(proj: StatusBarProjection; gapCells: int): int =
  let count = proj.left.len + proj.center.len + proj.right.len
  if count == 0:
    return 0
  for s in proj.left: result += s.text.len
  for s in proj.center: result += s.text.len
  for s in proj.right: result += s.text.len
  result += max(0, count - 1) * gapCells

proc fitStatusBarSegments*(proj: StatusBarProjection; maxCells: int;
                           gapCells = 2): StatusBarProjection =
  ## Deterministically fit `proj` into `maxCells` columns (for narrow windows
  ## and terminals). Drops lowest-priority non-critical segments (`priority <
  ## CriticalPriorityFloor`) first while preserving relative zone order.
  result = proj
  if not result.visible or maxCells <= 0:
    return
  if totalCells(result, gapCells) <= maxCells:
    return

  # First pass: shorten any long git branch segment down to 12 cells.
  for i in 0 ..< result.left.len:
    if result.left[i].kind == ssGitBranch and result.left[i].text.len > 12:
      let dirty = result.left[i].text.endsWith("*")
      let base = if dirty: result.left[i].text[0 .. ^2] else: result.left[i].text
      result.left[i].text = formatGitBranchLabel(base, dirty, 12)

  # Second pass: drop lowest-priority non-critical segments until we fit.
  while totalCells(result, gapCells) > maxCells:
    var bestZone = szLeft
    var bestIdx = -1
    var bestPrio = CriticalPriorityFloor
    for i, s in result.left:
      if s.priority < bestPrio:
        bestPrio = s.priority
        bestZone = szLeft
        bestIdx = i
    for i, s in result.right:
      if s.priority < bestPrio:
        bestPrio = s.priority
        bestZone = szRight
        bestIdx = i
    if bestIdx < 0:
      break
    if bestZone == szLeft:
      result.left.delete(bestIdx)
    else:
      result.right.delete(bestIdx)
