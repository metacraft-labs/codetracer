## viewmodels/editor_chrome_settings.nim — editor gutter, scrollbar overview
## ruler, and status bar configuration as one shared pure value for every
## front end, plus pure proportional overview-ruler projection.
##
## Owns:
## 1. **Configuration values & YAML parsing** for the `editor:` block's
##    `scrollbar:`, `gutter:`, and `statusBar:` sub-trees:
##
##        editor:
##          scrollbar:
##            visibility: auto         # auto | always | hover | never
##            overviewRuler:
##              enabled: true
##              lanes: 3               # 1..3 | unified | two-lane | three-lane
##              showDiagnostics: true
##              showGitChanges: true
##              showExecutionLine: true
##              showBreakpoints: true
##              showSearchMatches: true
##              showCursor: true
##          gutter:
##            showGitChanges: true
##            showFoldControls: mouseover  # mouseover | always | never
##            highlightActiveLineNumber: true
##          statusBar:
##            visible: true
##            compact: false
##
## 2. **Overview-ruler lane assignment & proportional tick projection**:
##    pure, deterministic, pixel-bucketed projection from logical markers
##    (`OverviewMarker`) into track coordinates (`ProjectedOverviewTick`),
##    filtered by each toggle in `OverviewRulerConfig`.
##
## Pure: no DOM, no clock, no filesystem. C and JavaScript backends.

import std/[math, strutils, tables, algorithm]
import ../../../common/config_toml

type
  ScrollbarVisibility* = enum
    svAuto = "auto"
    svAlways = "always"
    svHover = "hover"
    svNever = "never"

  FoldControlsMode* = enum
    fcmMouseover = "mouseover"
    fcmAlways = "always"
    fcmNever = "never"

  GutterStyle* = enum
    gsRail = "rail"
    gsNested = "nested"
    gsIdeFull = "ide-full"
    gsCompact = "compact"

  GutterDiagnosticKind* = enum
    gdkNone = "none"
    gdkError = "error"
    gdkWarning = "warning"
    gdkInfo = "info"
    gdkHint = "hint"
    gdkQuickFix = "quick-fix"

  OverviewRulerConfig* = object
    enabled*: bool
    lanes*: int
      ## 1..3 (1 = unified, 2 = two-lane, 3 = three-lane)
    showDiagnostics*: bool
    showGitChanges*: bool
    showExecutionLine*: bool
    showBreakpoints*: bool
    showSearchMatches*: bool
    showCursor*: bool

  ScrollbarConfig* = object
    visibility*: ScrollbarVisibility
    overviewRuler*: OverviewRulerConfig

  GutterConfig* = object
    style*: GutterStyle
    showGitChanges*: bool
    showDiagnostics*: bool
    showFoldControls*: FoldControlsMode
    highlightActiveLineNumber*: bool

  StatusBarConfig* = object
    visible*: bool
    compact*: bool
    showDiagnostics*: bool
    showCursorPosition*: bool
    showDebugPosition*: bool
    showGitBranch*: bool
    showLanguage*: bool
    showEncoding*: bool
    showIndentation*: bool
    showLineEndings*: bool
    showWordWrap*: bool
    showKeymapMode*: bool

  LowLevelEditorConfig* = object
    demangleNimIdentifiers*: bool

  EditorChromeSettings* = object
    scrollbar*: ScrollbarConfig
    gutter*: GutterConfig
    statusBar*: StatusBarConfig
    lowLevel*: LowLevelEditorConfig

  OverviewMarkerKind* = enum
    omError = "error"
    omWarning = "warning"
    omInfo = "info"
    omGitAdded = "git-added"
    omGitModified = "git-modified"
    omGitDeleted = "git-deleted"
    omExecutionLine = "execution-line"
    omBreakpoint = "breakpoint"
    omBreakpointDisabled = "breakpoint-disabled"
    omTracepoint = "tracepoint"
    omSearchMatch = "search-match"
    omCurrentSearchMatch = "current-search-match"
    omCursor = "cursor"

  OverviewMarker* = object
    line1*: int
    kind*: OverviewMarkerKind
    tooltip*: string

  ProjectedOverviewTick* = object
    line1*: int
    kind*: OverviewMarkerKind
    lane*: int
    topPx*: float
    heightPx*: float
    leftPx*: float
    widthPx*: float
    tooltip*: string
    priority*: int

const
  MinOverviewLanes* = 1
  MaxOverviewLanes* = 3
  DefaultOverviewLanes* = 3
  DefaultOverviewTrackPx* = 10
  OverviewTickHeightPx* = 3.0
  OverviewCursorHeightPx* = 2.0
  OverviewBucketPx* = 2

  DefaultOverviewRulerConfig* = OverviewRulerConfig(
    enabled: true,
    lanes: DefaultOverviewLanes,
    showDiagnostics: true,
    showGitChanges: true,
    showExecutionLine: true,
    showBreakpoints: true,
    showSearchMatches: true,
    showCursor: true
  )

  DefaultScrollbarConfig* = ScrollbarConfig(
    visibility: svAuto,
    overviewRuler: DefaultOverviewRulerConfig
  )

  DefaultGutterConfig* = GutterConfig(
    style: gsRail,
    showGitChanges: true,
    showDiagnostics: true,
    showFoldControls: fcmMouseover,
    highlightActiveLineNumber: true
  )

  DefaultStatusBarConfig* = StatusBarConfig(
    visible: true,
    compact: false,
    showDiagnostics: true,
    showCursorPosition: true,
    showDebugPosition: true,
    showGitBranch: true,
    showLanguage: true,
    showEncoding: true,
    showIndentation: true,
    showLineEndings: true,
    showWordWrap: true,
    showKeymapMode: true
  )

  DefaultLowLevelEditorConfig* = LowLevelEditorConfig(
    demangleNimIdentifiers: true
  )

  DefaultEditorChromeSettings* = EditorChromeSettings(
    scrollbar: DefaultScrollbarConfig,
    gutter: DefaultGutterConfig,
    statusBar: DefaultStatusBarConfig,
    lowLevel: DefaultLowLevelEditorConfig
  )

# ---------------------------------------------------------------------------
# Normalization & parsing
# ---------------------------------------------------------------------------

func normalizeWord(word: string): string =
  word.strip.strip(chars = {'"', '\''}).toLowerAscii

func parseBoolSetting*(word: string): tuple[ok: bool; value: bool] =
  case normalizeWord(word)
  of "true", "on", "yes", "1": (true, true)
  of "false", "off", "no", "0": (true, false)
  else: (false, false)

func parseScrollbarVisibility*(word: string): tuple[ok: bool; value: ScrollbarVisibility] =
  case normalizeWord(word)
  of "auto": (true, svAuto)
  of "always", "visible": (true, svAlways)
  of "hover": (true, svHover)
  of "never", "hidden", "none": (true, svNever)
  else: (false, svAuto)

func parseOverviewRulerLanes*(word: string): tuple[ok: bool; value: int] =
  let w = normalizeWord(word)
  case w
  of "1", "unified", "single": (true, 1)
  of "2", "two", "two-lane": (true, 2)
  of "3", "three", "three-lane": (true, 3)
  else:
    try:
      let n = parseInt(w)
      if n >= MinOverviewLanes and n <= MaxOverviewLanes: (true, n)
      else: (false, DefaultOverviewLanes)
    except ValueError:
      (false, DefaultOverviewLanes)

func parseFoldControlsMode*(word: string): tuple[ok: bool; value: FoldControlsMode] =
  case normalizeWord(word)
  of "mouseover", "hover", "auto": (true, fcmMouseover)
  of "always", "visible": (true, fcmAlways)
  of "never", "hidden", "off", "none": (true, fcmNever)
  else: (false, fcmMouseover)

func parseGutterStyle*(word: string): tuple[ok: bool; value: GutterStyle] =
  case normalizeWord(word)
  of "rail", "left-rail", "left", "default": (true, gsRail)
  of "nested", "centered", "overlay": (true, gsNested)
  of "ide-full", "ide", "full": (true, gsIdeFull)
  of "compact", "slim", "dense": (true, gsCompact)
  else: (false, gsRail)

func normalized*(cfg: OverviewRulerConfig): OverviewRulerConfig =
  ## Ensure `lanes` is always within `1..3`.
  result = cfg
  if result.lanes < MinOverviewLanes or result.lanes > MaxOverviewLanes:
    result.lanes = DefaultOverviewLanes

func normalized*(s: EditorChromeSettings): EditorChromeSettings =
  ## Ensure zero-initialized or partially populated settings are valid.
  result = s
  result.scrollbar.overviewRuler = result.scrollbar.overviewRuler.normalized

proc applyChromeEntry*(s: var EditorChromeSettings; pathKey, value: string;
                       problems: var seq[string]) =
  ## Apply one normalized dotted key under `editor:` (e.g.
  ## `"scrollbar.visibility"`, `"scrollbar.overviewRuler.lanes"`,
  ## `"gutter.showFoldControls"`, `"statusBar.compact"`).
  ## Unknown keys are ignored so unrelated `editor:` keys (e.g. `wordWrap`)
  ## coexist cleanly.
  case pathKey
  of "scrollbar.visibility":
    let (ok, v) = parseScrollbarVisibility(value)
    if ok: s.scrollbar.visibility = v
    else: problems.add "editor.scrollbar.visibility is auto, always, hover or " &
                       "never, not '" & value & "'"
  of "scrollbar.overviewRuler.enabled":
    let (ok, v) = parseBoolSetting(value)
    if ok: s.scrollbar.overviewRuler.enabled = v
    else: problems.add "editor.scrollbar.overviewRuler.enabled is true or false, not '" &
                       value & "'"
  of "scrollbar.overviewRuler.lanes":
    let (ok, v) = parseOverviewRulerLanes(value)
    if ok: s.scrollbar.overviewRuler.lanes = v
    else: problems.add "editor.scrollbar.overviewRuler.lanes is 1..3 (or unified/two-lane/three-lane), not '" &
                       value & "'"
  of "scrollbar.overviewRuler.showDiagnostics":
    let (ok, v) = parseBoolSetting(value)
    if ok: s.scrollbar.overviewRuler.showDiagnostics = v
    else: problems.add "editor.scrollbar.overviewRuler.showDiagnostics is true or false, not '" &
                       value & "'"
  of "scrollbar.overviewRuler.showGitChanges":
    let (ok, v) = parseBoolSetting(value)
    if ok: s.scrollbar.overviewRuler.showGitChanges = v
    else: problems.add "editor.scrollbar.overviewRuler.showGitChanges is true or false, not '" &
                       value & "'"
  of "scrollbar.overviewRuler.showExecutionLine":
    let (ok, v) = parseBoolSetting(value)
    if ok: s.scrollbar.overviewRuler.showExecutionLine = v
    else: problems.add "editor.scrollbar.overviewRuler.showExecutionLine is true or false, not '" &
                       value & "'"
  of "scrollbar.overviewRuler.showBreakpoints":
    let (ok, v) = parseBoolSetting(value)
    if ok: s.scrollbar.overviewRuler.showBreakpoints = v
    else: problems.add "editor.scrollbar.overviewRuler.showBreakpoints is true or false, not '" &
                       value & "'"
  of "scrollbar.overviewRuler.showSearchMatches":
    let (ok, v) = parseBoolSetting(value)
    if ok: s.scrollbar.overviewRuler.showSearchMatches = v
    else: problems.add "editor.scrollbar.overviewRuler.showSearchMatches is true or false, not '" &
                       value & "'"
  of "scrollbar.overviewRuler.showCursor":
    let (ok, v) = parseBoolSetting(value)
    if ok: s.scrollbar.overviewRuler.showCursor = v
    else: problems.add "editor.scrollbar.overviewRuler.showCursor is true or false, not '" &
                       value & "'"
  of "gutter.style":
    let (ok, v) = parseGutterStyle(value)
    if ok: s.gutter.style = v
    else: problems.add "editor.gutter.style is rail, nested, ide-full or compact, not '" &
                       value & "'"
  of "gutter.showGitChanges":
    let (ok, v) = parseBoolSetting(value)
    if ok: s.gutter.showGitChanges = v
    else: problems.add "editor.gutter.showGitChanges is true or false, not '" &
                       value & "'"
  of "gutter.showDiagnostics":
    let (ok, v) = parseBoolSetting(value)
    if ok: s.gutter.showDiagnostics = v
    else: problems.add "editor.gutter.showDiagnostics is true or false, not '" &
                       value & "'"
  of "gutter.showFoldControls":
    let (ok, v) = parseFoldControlsMode(value)
    if ok: s.gutter.showFoldControls = v
    else: problems.add "editor.gutter.showFoldControls is mouseover, always or never, not '" &
                       value & "'"
  of "gutter.highlightActiveLineNumber":
    let (ok, v) = parseBoolSetting(value)
    if ok: s.gutter.highlightActiveLineNumber = v
    else: problems.add "editor.gutter.highlightActiveLineNumber is true or false, not '" &
                       value & "'"
  of "statusBar.visible":
    let (ok, v) = parseBoolSetting(value)
    if ok: s.statusBar.visible = v
    else: problems.add "editor.statusBar.visible is true or false, not '" &
                       value & "'"
  of "statusBar.compact":
    let (ok, v) = parseBoolSetting(value)
    if ok: s.statusBar.compact = v
    else: problems.add "editor.statusBar.compact is true or false, not '" &
                       value & "'"
  of "statusBar.showDiagnostics":
    let (ok, v) = parseBoolSetting(value)
    if ok: s.statusBar.showDiagnostics = v
    else: problems.add "editor.statusBar.showDiagnostics is true or false, not '" &
                       value & "'"
  of "statusBar.showCursorPosition":
    let (ok, v) = parseBoolSetting(value)
    if ok: s.statusBar.showCursorPosition = v
    else: problems.add "editor.statusBar.showCursorPosition is true or false, not '" &
                       value & "'"
  of "statusBar.showDebugPosition":
    let (ok, v) = parseBoolSetting(value)
    if ok: s.statusBar.showDebugPosition = v
    else: problems.add "editor.statusBar.showDebugPosition is true or false, not '" &
                       value & "'"
  of "statusBar.showGitBranch":
    let (ok, v) = parseBoolSetting(value)
    if ok: s.statusBar.showGitBranch = v
    else: problems.add "editor.statusBar.showGitBranch is true or false, not '" &
                       value & "'"
  of "statusBar.showLanguage":
    let (ok, v) = parseBoolSetting(value)
    if ok: s.statusBar.showLanguage = v
    else: problems.add "editor.statusBar.showLanguage is true or false, not '" &
                       value & "'"
  of "statusBar.showEncoding":
    let (ok, v) = parseBoolSetting(value)
    if ok: s.statusBar.showEncoding = v
    else: problems.add "editor.statusBar.showEncoding is true or false, not '" &
                       value & "'"
  of "statusBar.showIndentation":
    let (ok, v) = parseBoolSetting(value)
    if ok: s.statusBar.showIndentation = v
    else: problems.add "editor.statusBar.showIndentation is true or false, not '" &
                       value & "'"
  of "statusBar.showLineEndings":
    let (ok, v) = parseBoolSetting(value)
    if ok: s.statusBar.showLineEndings = v
    else: problems.add "editor.statusBar.showLineEndings is true or false, not '" &
                       value & "'"
  of "statusBar.showWordWrap":
    let (ok, v) = parseBoolSetting(value)
    if ok: s.statusBar.showWordWrap = v
    else: problems.add "editor.statusBar.showWordWrap is true or false, not '" &
                       value & "'"
  of "statusBar.showKeymapMode":
    let (ok, v) = parseBoolSetting(value)
    if ok: s.statusBar.showKeymapMode = v
    else: problems.add "editor.statusBar.showKeymapMode is true or false, not '" &
                       value & "'"
  of "lowLevel.demangleNimIdentifiers":
    let (ok, v) = parseBoolSetting(value)
    if ok: s.lowLevel.demangleNimIdentifiers = v
    else: problems.add "editor.lowLevel.demangleNimIdentifiers is true or false, not '" &
                       value & "'"
  else:
    discard

proc editorChromeSettingsOfConfigText*(text: string): tuple[
    settings: EditorChromeSettings; problems: seq[string]] =
  ## Parse the `editor` block's `scrollbar`, `gutter`, `statusBar`, and
  ## `lowLevel` sub-trees from either TOML (`config.toml`) or legacy YAML
  ## (`.config.yaml`). Missing entries resolve to `DefaultEditorChromeSettings`.
  result.settings = DefaultEditorChromeSettings
  if isLikelyToml(text):
    let parsed = parseTomlConfig(text)
    if not parsed.ok:
      result.problems.add "config.toml line " & $parsed.errorLine & ": " & parsed.errorMessage
      return
    for fullKey, val in parsed.values:
      if fullKey.startsWith("editor."):
        applyChromeEntry(result.settings, fullKey["editor.".len .. ^1],
                         val.asString(), result.problems)
    return
  var inEditor = false
  var stack: seq[tuple[indent: int; name: string]] = @[]
  for raw in text.splitLines:
    var line = raw
    let hash = line.find(" #")
    if hash >= 0: line = line[0 ..< hash]
    let stripped = line.strip
    if stripped.len == 0 or stripped.startsWith("#"):
      continue
    var indent = 0
    while indent < line.len and line[indent] in {' ', '\t'}:
      indent += (if line[indent] == '\t': 2 else: 1)
    if indent == 0:
      inEditor = stripped == "editor:"
      stack.setLen(0)
      continue
    if not inEditor:
      continue
    let colon = stripped.find(':')
    if colon <= 0:
      continue
    let key = stripped[0 ..< colon].strip
    let value = stripped[colon + 1 .. ^1].strip
    while stack.len > 0 and stack[^1].indent >= indent:
      discard stack.pop()
    if value.len == 0:
      stack.add (indent, key)
      continue
    var fullKey = ""
    for item in stack:
      fullKey.add item.name & "."
    fullKey.add key
    applyChromeEntry(result.settings, fullKey, value, result.problems)

# ---------------------------------------------------------------------------
# Overview ruler projection
# ---------------------------------------------------------------------------

func isEnabled*(cfg: OverviewRulerConfig; kind: OverviewMarkerKind): bool =
  ## Whether `kind` should be drawn under `cfg`.
  if not cfg.enabled:
    return false
  case kind
  of omError, omWarning, omInfo:
    cfg.showDiagnostics
  of omGitAdded, omGitModified, omGitDeleted:
    cfg.showGitChanges
  of omExecutionLine:
    cfg.showExecutionLine
  of omBreakpoint, omBreakpointDisabled, omTracepoint:
    cfg.showBreakpoints
  of omSearchMatch, omCurrentSearchMatch:
    cfg.showSearchMatches
  of omCursor:
    cfg.showCursor

func markerPriority*(kind: OverviewMarkerKind): int =
  ## Higher number wins when two markers fall in the same `(lane, pixelBucket)`.
  case kind
  of omExecutionLine: 130
  of omError: 120
  of omWarning: 110
  of omBreakpoint: 100
  of omCurrentSearchMatch: 90
  of omGitDeleted: 80
  of omGitModified: 70
  of omGitAdded: 60
  of omSearchMatch: 50
  of omTracepoint: 40
  of omBreakpointDisabled: 30
  of omInfo: 20
  of omCursor: 10

func laneOf*(kind: OverviewMarkerKind; laneCount: int): int =
  ## Zero-based lane index (`0 ..< lanes`) for `kind`.
  ## - 3 lanes (VS Code default):
  ##     0 (left)   = git diff changes
  ##     1 (center) = search matches, breakpoints/tracepoints, execution line
  ##     2 (right)  = diagnostics (error/warning/info) and active cursor
  ## - 2 lanes:
  ##     0 (left)   = git diff, search matches, breakpoints/tracepoints
  ##     1 (right)  = diagnostics, execution line, cursor
  ## - 1 lane (unified):
  ##     0 (full)   = all markers
  let n = clamp(laneCount, MinOverviewLanes, MaxOverviewLanes)
  if n == 1:
    return 0
  if n == 2:
    return case kind
      of omError, omWarning, omInfo, omExecutionLine, omCursor: 1
      else: 0
  case kind
  of omGitAdded, omGitModified, omGitDeleted: 0
  of omSearchMatch, omCurrentSearchMatch, omBreakpoint, omBreakpointDisabled,
     omTracepoint, omExecutionLine: 1
  of omError, omWarning, omInfo, omCursor: 2

func laneGeometry*(lane, laneCount: int;
                   trackWidthPx = DefaultOverviewTrackPx): tuple[leftPx, widthPx: float] =
  ## Horizontal placement of `lane` inside a vertical scrollbar track of width
  ## `trackWidthPx` (default 10px: 1px outer margin, 2px lanes, 1px inter-lane gaps).
  let n = clamp(laneCount, MinOverviewLanes, MaxOverviewLanes)
  let l = clamp(lane, 0, n - 1)
  let w = float(max(4, trackWidthPx))
  if n == 1:
    let pad = max(1.0, floor(w * 0.2))
    return (pad, max(2.0, w - 2.0 * pad))
  let pad = 1.0
  let gap = 1.0
  let avail = max(float(n), w - 2.0 * pad - gap * float(n - 1))
  let laneW = avail / float(n)
  (pad + float(l) * (laneW + gap), laneW)

func defaultTooltip*(kind: OverviewMarkerKind; line1: int): string =
  let label = case kind
    of omError: "Error"
    of omWarning: "Warning"
    of omInfo: "Info"
    of omGitAdded: "Added line"
    of omGitModified: "Modified line"
    of omGitDeleted: "Deleted line"
    of omExecutionLine: "Execution line"
    of omBreakpoint: "Breakpoint"
    of omBreakpointDisabled: "Disabled breakpoint"
    of omTracepoint: "Tracepoint"
    of omSearchMatch: "Search match"
    of omCurrentSearchMatch: "Current search match"
    of omCursor: "Cursor"
  "Line " & $line1 & ": " & label

func lineForOverviewY*(yPx: float; lineCount, viewportHeightPx: int): int =
  ## Inverse of proportional marker mapping: click `yPx` in the overview ruler
  ## maps to a 1-based line in `1 .. max(1, lineCount)`.
  if lineCount <= 1 or viewportHeightPx <= 0:
    return 1
  let ratio = clamp(yPx / float(viewportHeightPx), 0.0, 1.0)
  clamp(int(floor(ratio * float(lineCount))) + 1, 1, lineCount)

proc projectOverviewRuler*(markers: openArray[OverviewMarker];
                           lineCount, viewportHeightPx: int;
                           cfg: OverviewRulerConfig;
                           trackWidthPx = DefaultOverviewTrackPx): seq[ProjectedOverviewTick] =
  ## Project logical markers into pixel-bucketed overview-ruler ticks.
  ## At most one tick is emitted per `(lane, 2px vertical bucket)`, keeping the
  ## highest-priority marker so even huge files with thousands of matches remain
  ## crisp and O(viewportHeight) in DOM nodes.
  let c = cfg.normalized
  if not c.enabled or lineCount <= 0 or viewportHeightPx <= 0 or markers.len == 0:
    return @[]
  let vh = float(viewportHeightPx)
  var buckets = initTable[(int, int), ProjectedOverviewTick]()
  for m in markers:
    if not c.isEnabled(m.kind):
      continue
    let line1 = clamp(m.line1, 1, lineCount)
    let lane = laneOf(m.kind, c.lanes)
    let tickH = if m.kind == omCursor: OverviewCursorHeightPx else: OverviewTickHeightPx
    let ratio = if lineCount <= 1: 0.0
                else: float(line1 - 1) / float(lineCount)
    let maxTop = max(1.0, vh - tickH - 1.0)
    let topPx = clamp(floor(ratio * vh), 1.0, maxTop)
    let bucketY = int(topPx) div OverviewBucketPx
    let key = (lane, bucketY)
    let prio = markerPriority(m.kind)
    let (leftPx, widthPx) = laneGeometry(lane, c.lanes, trackWidthPx)
    let tip = if m.tooltip.len > 0: m.tooltip else: defaultTooltip(m.kind, line1)
    let candidate = ProjectedOverviewTick(
      line1: line1,
      kind: m.kind,
      lane: lane,
      topPx: topPx,
      heightPx: tickH,
      leftPx: leftPx,
      widthPx: widthPx,
      tooltip: tip,
      priority: prio
    )
    if buckets.hasKey(key):
      let existing = buckets[key]
      if candidate.priority > existing.priority or
         (candidate.priority == existing.priority and candidate.line1 < existing.line1):
        buckets[key] = candidate
    else:
      buckets[key] = candidate
  result = newSeqOfCap[ProjectedOverviewTick](buckets.len)
  for _, tick in buckets:
    result.add tick
  result.sort proc(a, b: ProjectedOverviewTick): int =
    result = cmp(a.lane, b.lane)
    if result == 0:
      result = cmp(a.topPx, b.topPx)
    if result == 0:
      result = cmp(a.line1, b.line1)
