## LAYER RULE — `src/frontend/tui/app/` is the SDK-CONSUMING half of the TUI.
## See `app/cli.nim`'s header for the rule and
## `src/frontend/tui/tests/test_tui_facade_boundary.nim` for the walk that
## enforces it.
##
## app/views/visual_replay_panes.nim — PLAT-59 + Visual Polish. The terminal's
## Pixel History and Shader Debug panes (Visual-Replay.md § Pixel History Tab,
## § Shader Debug Tab; CodeTracer-TUI-Graphics.md §6).
##
## Two panes of the state area, added with the Video Player when a recording
## carries graphics. Both are pure functions of a value, as every pane here
## is: the binding (`app/frame_viewer_binding.nim`) reads the ViewModels and
## fills the models below; this module paints them and answers what a press
## at a cell names.
##
##   * **Pixel History** — §6.1's "list with a status column": one row per
##     draw call that wrote the picked pixel, in the desktop's words (`Draw 9
##     GEID 902 Passed`, the three colours as swatches, the four tests), the
##     selected row's colour values with inline swatches under the list.
##   * **Shader Debug** — §6.3: syntax-highlighted shader/CSS source (through
##     `codetracer-tui`'s own `viewmodel/syntax/lexical` highlighter & `source_pane`
##     editor theme palette) with the step's line marked using the execution-line
##     surface while preserving syntax foregrounds, syntax-highlighted step
##     instruction, and variables & registers rendered with the real `Variables`
##     panel's `tree_node.treeRowLayout` controls (category tags, expanders,
##     aligned Name / Type / Value columns, `PValue` type-coloured values, and
##     selection highlight).

import std/strutils

import isonim_tui

import ../layout/cells
import ./styled_row
import ./tree_node
import ./source_pane
import ../../../viewmodel/syntax/lexical
import ../../../../common/value_presentation
from ../../../../common/terminal_graphics import Rgb
from ./frame_viewer import rgbSpelling
from codetracer_embed import PixelHistoryLoadingText, ShaderDebugLoadingText,
  VideoPlayerAction, ScrubAxis, categoryTag, vcLocal, vcRegister

export styled_row

type
  HistoryPaneRow* = object
    ## One entry of the pixel history, in the desktop's words
    ## (`pixel_history_vm.drawText` / `geidText` / `passText` / `testsText`).
    index*: int
    draw*, geid*, pass*, tests*: string
    passed*: bool
    pre*, shader*, post*: Rgb
      ## The three colours (pre-modify, shader output, post-modify).
    preText*, shaderText*, postText*: string
      ## Their channel values, `0.94, 0.71, 0.13, 1.00`.

  PixelHistoryPaneModel* = object
    loaded*: bool
      ## A session supplied the pane (the recording carries graphics).
    header*: string
      ## `Pixel 12, 34 frame 2`, or that none is picked.
    loading*: bool
    error*: string
    empty*: string
      ## The words when the list is empty and nothing is loading.
    rows*: seq[HistoryPaneRow]
    selected*: int
      ## The selected row's index, -1 for none.
    scrollTop*: int

  ShaderValueRow* = object
    name*, valueType*, value*: string
    modified*: bool

  ShaderDebugPaneModel* = object
    loaded*: bool
    loading*: bool
    error*: string
    empty*: string
    context*: string
      ## `Pixel 12, 34 frame 2 draw 5 GEID 501`.
    stage*: string
      ## `fragment / main`.
    step*: string
      ## `Step 1 / 3`.
    stepIndex*, stepCount*: int
    sourceLines*: seq[string]
    sourcePath*: string
      ## Optional file path hint (e.g. `.css`, `.frag`, `.wgsl`) when known.
    currentLine*: int
      ## The step's source line (1-based), 0 for none.
    instruction*: string
    variables*, registers*: seq[ShaderValueRow]
    selectedVar*: string
      ## Selected variable/register name for `Variables`-panel row highlight.
    expandedVars*: seq[string]
      ## Names of composite variables/registers expanded to show child fields.
    hasInfo*: bool
      ## A trace arrived (the body is drawn).

  ShaderButton* = enum
    sbFirst = "First"
    sbBack = "Back"
    sbStep = "Step"
    sbLast = "Last"
      ## The desktop's toolbar buttons, in its words and order.

  VisualPaneTargetKind* = enum
    vtNone
    vtHistoryRow     ## `index`: a pixel-history row
    vtShaderButton   ## `button`: a shader step button

  VisualPaneTarget* = object
    kind*: VisualPaneTargetKind
    index*: int
    button*: ShaderButton

  VisualActKind* = enum
    ## What a Visual Replay pane asks the HOST to do with the session's
    ## `VisualReplayPanesVM` (`TuiApp.visualAct`): this layer reads no
    ## ViewModel.
    vaPlayer        ## a transport control or key (`action`)
    vaScrubBegin    ## a press on a scrubber (`axis`, `position`)
    vaScrubDrag     ## the pointer moved while held
    vaScrubRelease  ## the release
    vaPickPixel     ## commit source pixel (`x`, `y`) — the magnifier's
    vaPickerState   ## the picker on (`on`) or off, without committing
    vaHistorySelect ## move the history's selection to row `index`
    vaHistoryActivate ## a history row's click: navigate (`index`)
    vaHistoryValueOrigin
      ## a history row's "Show value origin" (`index`): the host asks the
      ## pixel's origin question and says its answer (`note`)
    vaShaderStep    ## a shader step button (`button`)
    vaTick          ## the idle tick: answers, playback, a coalesced scrub

  VisualAct* = object
    kind*: VisualActKind
    action*: VideoPlayerAction
    axis*: ScrubAxis
    position*: int
    x*, y*: int
    index*: int
    on*: bool
    button*: ShaderButton
    nowMs*: float

  VisualActResult* = object
    note*: string
      ## The status line's words, "" for none.
    changed*: bool
      ## A pane's value changed: repaint.
    moved*: bool
      ## The debugger moved (the host has read every pane again).

  PixelHistoryPaneScreen* = object
    listTop*, listRows*: int
    top*: int
      ## The first row shown (the clamped scroll).
    painted*: seq[string]
      ## Every painted row's text, in order (for the suites).

  ShaderDebugPaneScreen* = object
    toolbarRow*: int
    buttons*: seq[tuple[button: ShaderButton, col, width: int]]
    sourceTop*, sourceRows*: int
    currentRow*: int
      ## The screen row of the step's source line, -1 when not shown.
    syntaxLexer*: LexerId
      ## Which highlighter tokenized `sourceLines` (`lxCss` / `lxShader` / …).
    highlightedTokens*: int
      ## Count of non-plain syntax spans painted across the visible source lines.
    variableRowsPainted*: int
      ## Count of variable + register rows painted via `tree_node.treeRowLayout`.
    painted*: seq[string]

const
  HeaderStyle = CellStyle(role: srChromeTitle)
  MutedStyle = CellStyle(role: srChromeMuted)
  ErrorStyle = CellStyle(role: srChromeError)
  PassStyle = CellStyle(role: srChromeSuccess)
  RowSelectedStyle = CellStyle(role: srChromeText, surface: srSurfaceSelection,
                               bold: true)
  ButtonStyle = CellStyle(role: srChromeText, surface: srSurfaceTopBar)
  GutterArrowStyle = CellStyle(role: srGutterExecutionPointer,
                               surface: srLineExecution, bold: true)
  ActiveLineNumStyle = CellStyle(role: srLineNumberActive,
                                 surface: srLineExecution, bold: true)
  LineNumStyle = CellStyle(role: srLineNumber, surface: srSurfaceEditor)
  SwatchText = "  "
    ## A swatch is two cells wide: a square on a 1:2 cell.

func clampHistoryTop*(rows, top, shown: int): int =
  if shown <= 0 or rows <= shown: 0
  else: max(0, min(top, rows - shown))

func revealHistoryRow*(m: PixelHistoryPaneModel; shown, row: int): int =
  ## The scroll that keeps `row` in view.
  if row < 0 or shown <= 0: return m.scrollTop
  if row < m.scrollTop: row
  elif row >= m.scrollTop + shown: row - shown + 1
  else: m.scrollTop

proc paintSpans(g: var StyledGrid; row, col, width: int;
                spans: seq[StyledSpan]): string =
  ## Paint `spans` from `col`, cut at `width` cells; the painted text.
  var at = col
  for span in spans:
    let room = col + width - at
    if room <= 0: break
    let fitted = truncateToCells(span.text, room)
    if fitted.len == 0: continue
    g.paint(row, at, fitted, span.style)
    at += cellWidthOf(fitted)
    result.add fitted

proc swatch(c: Rgb): StyledSpan =
  StyledSpan(text: SwatchText, style: CellStyle(bg: rgbSpelling(c)))

proc historyRowSpans*(r: HistoryPaneRow; selected: bool): seq[StyledSpan] =
  ## `Draw 9  GEID 902  Passed  ▉▉ ▉▉ ▉▉  Depth pass  Stencil pass …`
  let base = if selected: RowSelectedStyle else: DefaultCellStyle
  result.add StyledSpan(text: r.draw, style: base)
  result.add StyledSpan(text: "  " & r.geid, style: MutedStyle)
  result.add StyledSpan(text: "  " & r.pass,
                        style: (if r.passed: PassStyle else: ErrorStyle))
  result.add StyledSpan(text: "  ")
  result.add swatch(r.pre)
  result.add StyledSpan(text: " ")
  result.add swatch(r.shader)
  result.add StyledSpan(text: " ")
  result.add swatch(r.post)
  result.add StyledSpan(text: "  " & r.tests, style: MutedStyle)

proc paintPixelHistory*(g: var StyledGrid; area: CellArea;
                        m: PixelHistoryPaneModel): PixelHistoryPaneScreen =
  ## The pane: its header (the pixel), the loading / error / empty line, the
  ## rows, and the selected row's colour values with inline swatches on the
  ## last row.
  result.listTop = -1
  if area.width <= 0 or area.height <= 0:
    return
  var row = area.row
  let bottom = area.row + area.height
  result.painted.add g.paintSpans(row, area.col, area.width,
    @[StyledSpan(text: m.header, style: HeaderStyle)])
  inc row
  if m.loading and row < bottom:
    result.painted.add g.paintSpans(row, area.col, area.width,
      @[StyledSpan(text: PixelHistoryLoadingText, style: MutedStyle)])
    inc row
  if m.error.len > 0 and row < bottom:
    result.painted.add g.paintSpans(row, area.col, area.width,
      @[StyledSpan(text: m.error, style: ErrorStyle)])
    inc row
  if m.rows.len == 0:
    if not m.loading and m.error.len == 0 and row < bottom:
      result.painted.add g.paintSpans(row, area.col, area.width,
        @[StyledSpan(text: m.empty, style: MutedStyle)])
    return
  let detail = m.selected >= 0 and m.selected < m.rows.len
  let listRows = max(0, bottom - row - (if detail: 1 else: 0))
  result.listTop = row
  result.listRows = listRows
  result.top = clampHistoryTop(m.rows.len, m.scrollTop, listRows)
  var i = result.top
  while i < m.rows.len and row < area.row + area.height -
        (if detail: 1 else: 0):
    result.painted.add g.paintSpans(row, area.col, area.width,
      historyRowSpans(m.rows[i], i == m.selected))
    inc row
    inc i
  if detail and bottom - 1 > area.row:
    let r = m.rows[m.selected]
    var detailRow = min(bottom - 1, row)
    if row + 1 < bottom:
      # Dock the Pre / Shader / Post detail bar directly under the draw list
      # with a subtle horizontal rule instead of stranding it at the bottom.
      g.paint(row, area.col, "─".repeat(area.width),
              CellStyle(role: srBorderPane, surface: srSurfacePanel))
      detailRow = row + 1
    result.painted.add g.paintSpans(detailRow, area.col, area.width,
      @[StyledSpan(text: "Pre ", style: MutedStyle), swatch(r.pre),
        StyledSpan(text: " " & r.preText & "  ", style: DefaultCellStyle),
        StyledSpan(text: "Shader ", style: MutedStyle), swatch(r.shader),
        StyledSpan(text: " " & r.shaderText & "  ", style: DefaultCellStyle),
        StyledSpan(text: "Post ", style: MutedStyle), swatch(r.post),
        StyledSpan(text: " " & r.postText, style: DefaultCellStyle)])

func historyTargetAt*(s: PixelHistoryPaneScreen; m: PixelHistoryPaneModel;
                      row: int): VisualPaneTarget =
  ## What a press on screen row `row` names.
  if s.listTop < 0 or row < s.listTop or row >= s.listTop + s.listRows:
    return VisualPaneTarget(kind: vtNone)
  let i = s.top + (row - s.listTop)
  if i < 0 or i >= m.rows.len:
    return VisualPaneTarget(kind: vtNone)
  VisualPaneTarget(kind: vtHistoryRow, index: i)

# ---------------------------------------------------------------------------
# Shader Debug: syntax highlighting & Variables-panel value parsing
# ---------------------------------------------------------------------------

proc shaderLexerFor*(m: ShaderDebugPaneModel): LexerId =
  ## Choose the real `viewmodel/syntax/lexical` highlighter for `Shader Debug`:
  ## honours `sourcePath` when present, else auto-detects CSS/UI-compositing
  ## vs GLSL/WGSL/HLSL shader code.
  if m.sourcePath.len > 0:
    let byPath = lexerForPath(m.sourcePath)
    if byPath != lxNone:
      return byPath
  if looksLikeCssSource(m.sourceLines, m.stage):
    lxCss
  else:
    lxShader

proc parseShaderComponents(valueType, raw: string):
    seq[tuple[label, valType, valText: string]] =
  ## Extract structured components from composite shader/CSS values such as
  ## `vec4(0.31, 0.27, 0.90, 1.00)`, `rgba(79, 70, 229, 0.92)`, `(0.5, 0.5)`,
  ## or `0.94, 0.71, 0.13, 1.00` so `Shader Debug` variables render with real
  ## `Variables`-panel expanders and typed child rows.
  let s = raw.strip()
  var inner = s
  let lp = s.find('(')
  let rp = s.rfind(')')
  if lp >= 0 and rp > lp:
    inner = s[lp + 1 ..< rp]
  elif s.startsWith("[") and s.endsWith("]"):
    inner = s[1 .. ^2]
  elif not s.contains(','):
    return @[]
  let parts = inner.split(',')
  if parts.len < 2 or parts.len > 4:
    return @[]
  let lt = valueType.toLowerAscii()
  let isColor = "color" in lt or "rgba" in lt or s.toLowerAscii().startsWith("rgb")
  let labels =
    if isColor: ["r", "g", "b", "a"]
    else: ["x", "y", "z", "w"]
  let elemType =
    if "int" in lt or "ivec" in lt or "uvec" in lt: "int"
    else: "float"
  for idx, p in parts:
    let trimmed = p.strip()
    if trimmed.len > 0:
      result.add (labels[idx], elemType, trimmed)

proc shaderPValueOf*(valueType, raw: string): PValue =
  ## Convert a `ShaderValueRow` into a real `PValue` (`common/value_presentation`)
  ## so `tree_node.treeRowLayout` styles every shader variable & register with
  ## the exact same value-class palette as the main `Variables` panel.
  let s = raw.strip()
  let lt = valueType.toLowerAscii()
  if s.len == 0 or s == "null" or s == "none" or s == "nil":
    return scalar(pvkNil, (if s.len > 0: s else: "nil"), valueType)
  if s == "true" or s == "false" or lt == "bool":
    return scalar(pvkBool, s, valueType)
  if (s.startsWith("\"") and s.endsWith("\"")) or
     (s.startsWith("'") and s.endsWith("'")) or lt == "string":
    return scalar(pvkString, s, valueType)
  let comps = parseShaderComponents(valueType, s)
  if comps.len >= 2:
    var members: seq[PMember] = @[]
    for c in comps:
      members.add member(c.label, scalar(pvkFloat, c.valText, c.valType))
    return container(pvkRecord, members, typeName = valueType)
  if s.startsWith("0x") or s.startsWith("0X") or "ptr" in lt or "sampler" in lt:
    return scalar(pvkPointer, s, valueType)
  # Check numeric scalar (float or int, optional CSS unit like `4px` / `100%`)
  var numPart = s
  if numPart.endsWith("f") or numPart.endsWith("u") or numPart.endsWith("%"):
    numPart = numPart[0 .. ^2]
  elif numPart.endsWith("px") or numPart.endsWith("em") or numPart.endsWith("ms"):
    numPart = numPart[0 .. ^3]
  elif numPart.endsWith("rem") or numPart.endsWith("deg"):
    numPart = numPart[0 .. ^4]
  if numPart.len > 0:
    try:
      discard parseInt(numPart)
      return scalar(pvkInt, s, valueType)
    except ValueError:
      try:
        discard parseFloat(numPart)
        return scalar(pvkFloat, s, valueType)
      except ValueError:
        discard
  if s.startsWith("#") and s.len in {4, 5, 7, 9}:
    return scalar(pvkString, s, valueType)
  scalar(pvkRaw, s, valueType)

proc appendShaderValueRows(acc: var seq[seq[StyledSpan]];
                           title: string; tag: string; tagRole: SemanticRole;
                           rows: openArray[ShaderValueRow];
                           emptyText: string; width: int;
                           selectedVar: string;
                           expandedVars: seq[string];
                           glyphs: GlyphProfile;
                           varRowsCount: var int) =
  ## Render one section (`Variables` or `Registers`) using the real `Variables`
  ## panel's `tree_node.treeRowLayout` widget: scope header, category tag,
  ## expander/leaf glyph, aligned Name / Type / Value columns, and expandable
  ## child components.
  let scopeSpec = TreeRowSpec(
    kind: trkScope, name: title, depth: 0,
    expandable: true, expanded: true,
    memberCount: rows.len, width: width,
    tag: tag, tagRole: tagRole)
  acc.add treeRowLayout(scopeSpec, glyphs).spans
  if rows.len == 0:
    let noteSpec = TreeRowSpec(
      kind: trkNote, name: emptyText, depth: 1, memberCount: -1,
      width: width, tag: tag, tagRole: tagRole)
    acc.add treeRowLayout(noteSpec, glyphs).spans
    return
  for v in rows:
    let comps = parseShaderComponents(v.valueType, v.value)
    let isExp = comps.len >= 2
    let isOpen = isExp and (v.name in expandedVars)
    let pv = shaderPValueOf(v.valueType, v.value)
    let spec = TreeRowSpec(
      kind: trkVariable,
      name: v.name,
      typeName: v.valueType,
      value: v.value,
      depth: 1,
      expandable: isExp,
      expanded: isOpen,
      selected: selectedVar.len > 0 and selectedVar == v.name,
      modified: v.modified,
      memberCount: comps.len,
      presented: pv,
      width: width,
      tag: tag,
      tagRole: tagRole,
      controls: false,
      key: v.name)
    acc.add treeRowLayout(spec, glyphs).spans
    inc varRowsCount
    if isOpen:
      for c in comps:
        let childSpec = TreeRowSpec(
          kind: trkVariable,
          name: "." & c.label,
          typeName: c.valType,
          value: c.valText,
          depth: 2,
          expandable: false,
          expanded: false,
          memberCount: 0,
          presented: shaderPValueOf(c.valType, c.valText),
          width: width,
          tag: tag,
          tagRole: tagRole,
          controls: false,
          key: v.name & "." & c.label)
        acc.add treeRowLayout(childSpec, glyphs).spans
        inc varRowsCount

proc shaderButtonLabel(b: ShaderButton; ascii: bool): string =
  if ascii:
    return "[" & $b & "]"
  case b
  of sbFirst: " ⏮ First "
  of sbBack: " ⏴ Back "
  of sbStep: " ⏵ Step "
  of sbLast: " ⏭ Last "

proc paintShaderDebug*(g: var StyledGrid; area: CellArea;
                       m: ShaderDebugPaneModel): ShaderDebugPaneScreen =
  ## The pane: context line, step toolbar, syntax-highlighted shader/CSS source
  ## with execution-line highlight preserving syntax foregrounds, highlighted
  ## instruction line, and `Variables`-panel-rendered Variables & Registers.
  result.toolbarRow = -1
  result.currentRow = -1
  result.syntaxLexer = lxNone
  if area.width <= 0 or area.height <= 0:
    return
  var row = area.row
  let bottom = area.row + area.height
  result.painted.add g.paintSpans(row, area.col, area.width,
    @[StyledSpan(text: m.context, style: HeaderStyle)])
  inc row
  if m.loading and row < bottom:
    result.painted.add g.paintSpans(row, area.col, area.width,
      @[StyledSpan(text: ShaderDebugLoadingText, style: MutedStyle)])
    inc row
  if m.error.len > 0 and row < bottom:
    result.painted.add g.paintSpans(row, area.col, area.width,
      @[StyledSpan(text: m.error, style: ErrorStyle)])
    inc row
  if not m.hasInfo:
    if not m.loading and m.error.len == 0 and row < bottom:
      result.painted.add g.paintSpans(row, area.col, area.width,
        @[StyledSpan(text: m.empty, style: MutedStyle)])
    return
  if row >= bottom:
    return

  # The toolbar: stage, step, then the four refined step buttons.
  let ascii = g.glyphs.tier == tierAscii
  var col = area.col
  let right = area.col + area.width
  let head = m.stage & "  " & m.step & "  "
  let fitted = truncateToCells(head, right - col)
  g.paint(row, col, fitted, MutedStyle)
  col += cellWidthOf(fitted)
  var text = fitted
  var buttonsWidth = 0
  for b in ShaderButton:
    buttonsWidth += cellWidthOf(shaderButtonLabel(b, ascii)) + 1
  if col + buttonsWidth > right and row + 1 < area.row + area.height:
    result.painted.add text
    text = ""
    inc row
    col = area.col
  result.toolbarRow = row
  for b in ShaderButton:
    let label = shaderButtonLabel(b, ascii)
    let w = cellWidthOf(label)
    if col + w > right: break
    g.paint(row, col, label, ButtonStyle)
    result.buttons.add (button: b, col: col, width: w)
    col += w
    text.add label
    if b < ShaderButton.high and col < right:
      g.paint(row, col, " ", DefaultCellStyle)
      inc col
      text.add " "
  result.painted.add text
  inc row

  # The inspector's rows: syntax-highlighted instruction, then Variables and
  # Registers rendered through the real `Variables` panel (`tree_node.treeRowLayout`).
  let lexer = m.shaderLexerFor()
  result.syntaxLexer = lexer
  var inspector: seq[seq[StyledSpan]] = @[]
  var instrSpans = @[StyledSpan(text: "Instruction  ", style: MutedStyle)]
  if m.instruction.len > 0:
    var instrCtx = initialContext(lxShader)
    for run in tokenRuns(lxShader, m.instruction, instrCtx):
      instrSpans.add StyledSpan(text: run.text, style: tokenStyle(run.class))
  inspector.add instrSpans

  appendShaderValueRows(inspector, "Variables", categoryTag(vcLocal),
                        srCategoryLocal, m.variables, "No variables",
                        area.width, m.selectedVar, m.expandedVars, g.glyphs,
                        result.variableRowsPainted)
  appendShaderValueRows(inspector, "Registers", categoryTag(vcRegister),
                        srCategoryRegister, m.registers, "No registers",
                        area.width, m.selectedVar, m.expandedVars, g.glyphs,
                        result.variableRowsPainted)

  # The source takes what the inspector leaves, at least half the rest.
  let rest = bottom - row
  let sourceRows = max(min(m.sourceLines.len, rest - inspector.len),
                       min(m.sourceLines.len, rest div 2))
  result.sourceTop = row
  result.sourceRows = sourceRows

  # Keep the step's line in view.
  var first = 0
  if m.currentLine > 0 and sourceRows > 0 and m.currentLine > sourceRows:
    first = min(m.currentLine - (sourceRows div 2) - 1,
                max(0, m.sourceLines.len - sourceRows))

  # Tokenize from line 0 up to the last visible line so multi-line comments and
  # CSS declaration blocks carry accurate state into the visible window.
  var ctx = initialContext(lexer)
  for preIdx in 0 ..< first:
    if preIdx < m.sourceLines.len:
      discard tokenRuns(lexer, m.sourceLines[preIdx], ctx)

  for k in 0 ..< sourceRows:
    let n = first + k + 1
    if n > m.sourceLines.len: break
    let current = n == m.currentLine
    if current: result.currentRow = row
    let lineSurf = if current: srLineExecution else: srSurfaceEditor
    g.fillSurface(row, area.col, area.width, 1, lineSurf)
    let mark = if current: (if ascii: ">" else: "▶") else: " "
    var lineSpans: seq[StyledSpan] = @[
      StyledSpan(text: mark, style: (if current: GutterArrowStyle
                                     else: LineNumStyle)),
      StyledSpan(text: align($n, 3) & " ",
                 style: (if current: ActiveLineNumStyle else: LineNumStyle)),
    ]
    let runs = tokenRuns(lexer, m.sourceLines[n - 1], ctx)
    for run in runs:
      if run.class notin {tcPlain, tcIdentifier}:
        inc result.highlightedTokens
      var st = tokenStyle(run.class)
      st = st.withBackground(lineSurf)
      lineSpans.add StyledSpan(text: run.text, style: st)
    result.painted.add g.paintSpans(row, area.col, area.width, lineSpans)
    inc row

  for spans in inspector:
    if row >= bottom: break
    result.painted.add g.paintSpans(row, area.col, area.width, spans)
    inc row

func shaderTargetAt*(s: ShaderDebugPaneScreen; row, col: int):
    VisualPaneTarget =
  if row != s.toolbarRow or row < 0:
    return VisualPaneTarget(kind: vtNone)
  for b in s.buttons:
    if col >= b.col and col < b.col + b.width:
      return VisualPaneTarget(kind: vtShaderButton, button: b.button)
  VisualPaneTarget(kind: vtNone)
