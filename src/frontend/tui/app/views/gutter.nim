## LAYER RULE — `src/frontend/tui/app/` is the SDK-CONSUMING half of the TUI.
## See `app/cli.nim`'s header for the rule and
## `src/frontend/tui/tests/test_tui_facade_boundary.nim` for the walk that
## enforces it.
##
## app/views/gutter.nim — CTUI-5. The left edge of the source pane:
## CodeTracer-TUI.md §3.3.2's line numbers, breakpoint and tracepoint
## indicators, and the execution pointer.
##
## ## What §3.3.2 asks for, verbatim, and where each piece is
##
##   * "Right-aligned line number gutter with muted styling" — `gcLineNumber`,
##     `bright_black`. NOT `dim`: see `app/views/styled_row.nim`'s header —
##     libvterm has no dim bit, so a dim line number is a style the cross-tier
##     equality cannot check, and a muted colour is one it can.
##   * "Indicators in column 1 to 2: `●` (Red) active breakpoint, `◆` (Cyan)
##     active tracepoint, `○` (Muted) disabled breakpoint" — `GutterMark`, one
##     cell, at the pane's own first column.
##   * "`-->` (Bright Yellow/Cyan): current execution statement" — three cells,
##     between the number and the text, `bright_yellow` and bold. The
##     specification offers two colours; yellow is taken because cyan is
##     already the tracepoint's and two things in one gutter must not share a
##     colour.
##   * "Background highlight on current active execution line" — not painted
##     here. It is a property of the WHOLE row including the code, so
##     `app/views/source_pane.nim` applies it with `StyledGrid.restyle` after
##     both the gutter and the highlighter have decided their foregrounds.
##
## ## The gutter is a FUNCTION OF A VALUE, and that is what makes the
## ## fine-grained-subscription contract measurable
##
## `gutterRow` takes a `GutterLineSpec` — one line's number, mark, execution
## flag and provenance — and returns a `StyledRow`. No ViewModel, no signal, no
## renderer. CTUI-5's contract is that "changing the execution line
## re-evaluates the gutter and pointer cells, not the text buffer", and the way
## that is asserted is by re-composing two frames and counting the compositor's
## dirty regions and emitted bytes. That only means anything if the gutter for
## an UNCHANGED line is byte-identical between the two frames, which a pure
## function of the line's own value guarantees and a closure over a signal
## would not.
##
## ## Width is derived, not chosen
##
## `gutterWidth` is `mark + number + gap + pointer + gap`. The number's width
## comes from the file's own length (or, in heatmap mode, from the largest
## execution count), so a 117-line file gets a 3-column number field and a
## 12 000-line file gets 5 — and the code column moves with it rather than the
## numbers being truncated. A minimum of two digits keeps the gutter from
## twitching between 9 and 10 lines of a freshly opened file.

import std/strutils
import codetracer_ui_components
export codetracer_ui_components.GutterSnapshot,
       codetracer_ui_components.GutterLineSnapshot,
       codetracer_ui_components.lineAt,
       codetracer_ui_components.GutterStyle,
       codetracer_ui_components.VcsLineChangeKind,
       codetracer_ui_components.GutterDiagnosticKind,
       codetracer_ui_components.GutterFoldState

import ./styled_row

type
  GutterMark* = enum
    ## §3.3.2's three indicators, plus the absence of one.
    gmNone
    gmBreakpoint          ## `●`, red — an active breakpoint
    gmBreakpointDisabled  ## `○`, muted — a disabled breakpoint
    gmTracepoint          ## `◆`, cyan — a tracepoint: records without stopping
    gmBreakpointTracepoint
      ## `◉`, red: a line breakpoint and a tracepoint on one line. The glyph
      ## column has one cell, so the two share one mark (Editor-Pane.md MC.5).

  GutterMode* = enum
    ## Which number the gutter shows.
    gutLineNumbers
      ## §3.3.2's default: the line's own number.
    gutExecutionCounts
      ## §3.3.2's "Execution Frequency Heatmap (Optional Gutter Mode)": how
      ## often the line ran, coloured on a flame spectrum by
      ## `app/views/heatmap.nim`.

  GutterProvenance* = enum
    ## How much the pane may claim about the text beside this gutter.
    ##
    ## A gutter concern rather than only a header one, because CTUI-5's
    ## contract is that "a file served `savUnverified` must not look identical
    ## to one served `savVerified`", and a marker that lives only in a title
    ## row is off screen for a reader looking at line 400. The line numbers are
    ## the one thing on every row of the pane.
    gpVerified     ## the recording's own copy
    gpUnverified   ## a working-tree read, or a revision that could not be
                   ## confirmed
    gpAbsent       ## no source of any kind for this path

  GutterLineSpec* = object
    ## Everything one line's gutter is decided from.
    line*: int
      ## The 1-based source line. Shown in `gutLineNumbers` mode.
    numberText*: string
      ## What the number FIELD shows. Empty means "use `line`"; heatmap mode
      ## fills it with an execution count. A string rather than an int because
      ## the two modes format differently and a formatter with a mode flag in
      ## it is one branch further from the caller than it needs to be.
    numberStyle*: CellStyle
      ## The number field's style. Defaulted by `gutterRow` from `provenance`
      ## when left unset; heatmap mode supplies the flame colour.
    mark*: GutterMark
    hinted*: bool
      ## The pointer is over this line's empty glyph cell (gesture 7a).
    isExecutionLine*: bool
    isInspectionLine*: bool
      ## CTUI-6. This line is the one the CALL STACK pane's inspection cursor
      ## selected — the call site of an outer frame — and the debugger is NOT
      ## stopped here.
      ##
      ## A SECOND FLAG RATHER THAN A SECOND VALUE OF `isExecutionLine`, because
      ## CTUI-6's contract is that the two cursors are distinct and are rendered
      ## distinctly: a single flag with two meanings is exactly the conflation
      ## the contract forbids, and the pointer field would have to guess.
      ## `isExecutionLine` wins when both are true, which is the case where the
      ## inspected frame IS the frame the debugger is stopped in and the two
      ## cursors genuinely coincide.
    provenance*: GutterProvenance
    numberWidth*: int
      ## Cells reserved for the number field. `gutterWidth` is derived from
      ## this, so the two cannot disagree.
    vcsChange*: VcsLineChangeKind
      ## Live VCS line change from `GutterServicesVM` (`added`, `modified`, `deleted`).
    diagnostic*: GutterDiagnosticKind
      ## Live LSP / build diagnostic or quick-fix lightbulb from `GutterServicesVM`.
    hasQuickFix*: bool
    foldState*: GutterFoldState
      ## Live folding state (`gfsNone`, `gfsExpanded`, `gfsCollapsed`).
    gutterStyle*: GutterStyle
      ## Active configurable gutter style (`rail`, `nested`, `ide-full`, `compact`).

const
  GutterMarkCells* = 1
    ## §3.3.2's "column 1 to 2" is one glyph and the space after it; the space
    ## belongs to the number field's right alignment, so the mark itself is one
    ## cell.
  GutterPointerCells* = 3
    ## The pointer FIELD: ` ▸ ` — one single-width glyph with a cell either
    ## side, so the code column did not move when `-->` was replaced.
  GutterGapCells* = 1
  MinGutterNumberCells* = 2

  BreakpointGlyph* = canonical(grBreakpoint)
  BreakpointDisabledGlyph* = canonical(grBreakpointDisabled)
  TracepointGlyph* = canonical(grTracepoint)
  BreakpointTracepointGlyph* = canonical(grBreakpointTracepoint)
  ExecutionPointerMark = canonical(grExecPointer)
    ## PLAT-51 (CodeTracer-TUI.md §3.3.2, Native-Front-End-Parity.md §3): the
    ## desktop's execution mark is a small right-pointing triangle
    ## (`.gutter-highlight-active:before`,
    ## `public/resources/shared/highlight_line_arrow.svg`: 8 x 10.13, so
    ## width / height = 0.79). MEASURED, 2026-10-06, rendering each candidate
    ## at 200 px with Pillow: `▸` (U+25B8) is 1.00 (DejaVu Sans) / 1.03
    ## (JetBrains Mono) wide per unit of height, `►` (U+25BA) 1.54 / 2.03 — so
    ## `▸` is the closer shape. Never `▶` (U+25B6): many terminals give it an
    ## emoji presentation two cells wide, which shifts the gutter. The ASCII
    ## tier draws `>` (`borders.AsciiFallbacks`). It replaced `-->`.
  ExecutionPointerGlyph* = " " & ExecutionPointerMark & " "
  InspectionPointerMark = canonical(grInspectPointer)
    ## The inspection cursor's mark: the same shape, hollow (U+25B9, no emoji
    ## presentation either). The desktop draws no distinct mark for it, so it
    ## is the execution mark's outline rather than a second shape; the ASCII
    ## tier draws `)`, so the two stay distinct there too.
  InspectionPointerGlyph* = " " & InspectionPointerMark & " "
    ## CTUI-6's INSPECTION cursor in the source pane: the line an outer frame
    ## selected in the call stack pane points at.
    ##
    ## Three cells, like the execution pointer, so the code column does not move
    ## between them. A DIFFERENT GLYPH and a different colour, not a recolouring
    ## of the execution mark: a `regionText` read carries no colour at all, so a distinction
    ## made only in the palette would be invisible to exactly the Tier-2 read
    ## CTUI-6's verification gate asks for.
  NoPointerGlyph* = "   "
    ## Three spaces, so the code column does not move when the pointer leaves a
    ## line. A gutter that shrank on every line but one would make a step look
    ## like a horizontal jump.

  BreakpointStyle* = CellStyle(role: srGutterBreakpoint)
  BreakpointDisabledStyle* = CellStyle(role: srGutterBreakpointDisabled)
  BreakpointHintStyle* = CellStyle(role: srGutterBreakpointHint)
    ## The glyph column's hover hint (gesture 7a). A colour, because libvterm
    ## has no dim bit; `gutter.breakpoint.hint` on every front-end.
  TracepointStyle* = CellStyle(role: srGutterTracepoint)
  ExecutionPointerStyle* = CellStyle(role: srGutterExecutionPointer)
  InspectionPointerStyle* = CellStyle(role: srGutterInspectionPointer)
    ## The same cyan and the same bold as `frame_item.InspectedFrameStyle`, so
    ## the call stack pane's `>` and the source pane's ` > ` are visibly the one
    ## cursor in two places.
    ##
    ## Cyan is also the TRACEPOINT's colour, and that collision is deliberate
    ## rather than overlooked: the tracepoint lives in the mark cell at column
    ## 0 and the inspection cursor in the pointer field, so no row can show two
    ## cyan glyphs whose meaning a reader has to disambiguate by position alone
    ## — they are different columns with different glyphs.
  VerifiedLineNumberStyle* = CellStyle(role: srLineNumber)
  ActiveLineNumberStyle* = CellStyle(role: srLineNumberActive)
    ## The execution line's number (PLAT-47), the desktop's active line
    ## number. Only on verified source: an unverified or absent file keeps its
    ## provenance tint on every row, the execution line's included.
  UnverifiedLineNumberStyle* = CellStyle(role: srLineNumberUnverified)
    ## THE PROVENANCE TINT. `savUnverified` source is rendered — CTUI-4's seam
    ## says it must be — but it is never rendered as though it were the
    ## recording's own copy, and this is the half of that distinction which is
    ## visible on every row.
  AbsentLineNumberStyle* = CellStyle(role: srLineNumberAbsent)
  ExecutionLineBackground* = srLineExecution
    ## §3.3.2's "background highlight on current active execution line".
    ## Applied by `source_pane.nim` across the code column to the pane's
    ## right edge, as the desktop's Monaco band is (PLAT-47).

proc digitCount*(n: int): int =
  ## How many decimal digits `n` needs. Zero and negatives count as one.
  if n <= 9: return 1
  var v = n
  while v > 0:
    inc result
    v = v div 10

proc gutterNumberWidth*(largestNumber: int): int =
  ## Cells the number field needs for the largest value it will show.
  max(MinGutterNumberCells, digitCount(max(0, largestNumber)))

proc gutterWidth*(numberWidth: int): int =
  ## Total cells the gutter occupies, derived from the number field.
  GutterMarkCells + max(0, numberWidth) + GutterGapCells +
    GutterPointerCells + GutterGapCells

proc markGlyph*(mark: GutterMark; glyphs = DefaultGlyphs): string =
  case mark
  of gmNone: " "
  of gmBreakpoint: glyphs.glyph(grBreakpoint)
  of gmBreakpointDisabled: glyphs.glyph(grBreakpointDisabled)
  of gmTracepoint: glyphs.glyph(grTracepoint)
  of gmBreakpointTracepoint: glyphs.glyph(grBreakpointTracepoint)

proc markStyle*(mark: GutterMark): CellStyle =
  case mark
  of gmNone: DefaultCellStyle
  of gmBreakpoint: BreakpointStyle
  of gmBreakpointDisabled: BreakpointDisabledStyle
  of gmTracepoint: TracepointStyle
  of gmBreakpointTracepoint: BreakpointStyle

proc lineNumberStyle*(provenance: GutterProvenance): CellStyle =
  case provenance
  of gpVerified: VerifiedLineNumberStyle
  of gpUnverified: UnverifiedLineNumberStyle
  of gpAbsent: AbsentLineNumberStyle

proc initGutterLineSpec*(line: int; numberWidth: int;
                         mark = gmNone; isExecutionLine = false;
                         provenance = gpVerified;
                         numberText = "";
                         numberStyle = DefaultCellStyle;
                         isInspectionLine = false): GutterLineSpec =
  ## A spec with the defaults every caller would otherwise repeat.
  ##
  ## `isInspectionLine` is LAST and defaults to false, so every CTUI-5 call site
  ## builds exactly the spec it built before CTUI-6 existed.
  GutterLineSpec(line: line, numberText: numberText, numberStyle: numberStyle,
                 mark: mark, isExecutionLine: isExecutionLine,
                 isInspectionLine: isInspectionLine,
                 provenance: provenance, numberWidth: numberWidth)

proc applyGutterLineSnapshot*(spec: var GutterLineSpec;
                              snap: GutterLineSnapshot;
                              style: GutterStyle) =
  ## Populate live VCS, LSP diagnostic/quick-fix, folding, style, and debug
  ## marks onto a TUI `GutterLineSpec` from a `GutterServicesVM` snapshot.
  spec.vcsChange = snap.vcsChange
  spec.diagnostic = snap.diagnostic
  spec.hasQuickFix = snap.hasQuickFix
  spec.foldState = snap.foldState
  spec.gutterStyle = style
  if spec.mark == gmNone:
    spec.mark =
      case snap.debugGlyph
      of dgkNone: gmNone
      of dgkBreakpoint, dgkBreakpointConditional: gmBreakpoint
      of dgkBreakpointDisabled: gmBreakpointDisabled
      of dgkTracepoint: gmTracepoint
      of dgkBreakpointTracepoint: gmBreakpointTracepoint

proc gutterRow*(spec: GutterLineSpec; glyphs = DefaultGlyphs): StyledRow =
  ## One line's gutter, as styled spans, exactly `gutterWidth(spec.numberWidth)`
  ## cells wide.
  ##
  ## Four spans, always the same four, whatever the line: the mark, the number,
  ## the gap (or live VCS stripe), the pointer (or live diagnostic/quick-fix),
  ## and the trailing gap. Always-the-same-shape preserves the exact cell width
  ## (`gutterWidth`) and compositor strip-cache invariants.
  result = @[]
  if spec.hinted and spec.mark == gmNone:
    result.add StyledSpan(text: glyphs.glyph(grBreakpoint),
                          style: BreakpointHintStyle)
  else:
    result.add StyledSpan(text: markGlyph(spec.mark, glyphs),
                          style: markStyle(spec.mark))

  let number =
    if spec.numberText.len > 0: spec.numberText
    else: $spec.line
  let numStyle =
    if not spec.numberStyle.isDefault: spec.numberStyle
    elif spec.isExecutionLine and spec.provenance == gpVerified:
      # The desktop's ACTIVE line number (PLAT-47): the stop's line number is
      # lifted to the label tier, as Monaco's `.active-line-number` is.
      ActiveLineNumberStyle
    else: lineNumberStyle(spec.provenance)
  result.add StyledSpan(text: padLeft(number, spec.numberWidth),
                        style: numStyle)
  # The 1-cell gap right of the line number carries the live VCS stripe when
  # present (preserving exact cell width across all lines).
  case spec.vcsChange
  of vlcAdded:
    result.add StyledSpan(text: glyphs.glyph(grVcsChanged),
                          style: CellStyle(role: srGutterTracepoint))
  of vlcModified:
    result.add StyledSpan(text: glyphs.glyph(grVcsChanged),
                          style: ExecutionPointerStyle)
  of vlcDeletedAbove, vlcDeletedBelow:
    result.add StyledSpan(text: glyphs.glyph(grVcsDeleted), style: BreakpointStyle)
  of vlcNone:
    result.add StyledSpan(text: repeat(' ', GutterGapCells),
                          style: DefaultCellStyle)

  # THE POINTER FIELD CARRIES AT MOST ONE CURSOR, and the execution pointer
  # wins. When no execution/inspection cursor is on the line, live LSP
  # diagnostics / quick-fix indicators (or collapsed fold markers) render cleanly
  # in the 3-cell field without shifting code columns.
  if spec.isExecutionLine:
    result.add StyledSpan(text: glyphs.pointerField(grExecPointer),
                          style: ExecutionPointerStyle)
  elif spec.isInspectionLine:
    result.add StyledSpan(text: glyphs.pointerField(grInspectPointer),
                          style: InspectionPointerStyle)
  elif spec.diagnostic != gdkNone:
    case spec.diagnostic
    of gdkError:
      result.add StyledSpan(text: glyphs.pointerField(grDiagError), style: BreakpointStyle)
    of gdkWarning:
      result.add StyledSpan(text: glyphs.pointerField(grDiagWarning),
                            style: ExecutionPointerStyle)
    of gdkQuickFix:
      result.add StyledSpan(text: glyphs.pointerField(grDiagQuickFix),
                            style: ExecutionPointerStyle)
    of gdkInfo, gdkHint:
      result.add StyledSpan(text: glyphs.pointerField(grDiagInfo),
                            style: InspectionPointerStyle)
    of gdkNone:
      result.add StyledSpan(text: NoPointerGlyph, style: DefaultCellStyle)
  elif spec.foldState == gfsCollapsed:
    result.add StyledSpan(text: glyphs.pointerField(grFoldCollapsed),
                          style: VerifiedLineNumberStyle)
  else:
    result.add StyledSpan(text: NoPointerGlyph, style: DefaultCellStyle)
  result.add StyledSpan(text: repeat(' ', GutterGapCells),
                        style: DefaultCellStyle)
