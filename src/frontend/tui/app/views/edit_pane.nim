## LAYER RULE — `src/frontend/tui/app/` is the SDK-CONSUMING half of the TUI.
## See `app/cli.nim`'s header for the rule and
## `src/frontend/tui/tests/test_tui_facade_boundary.nim` for the walk that
## enforces it.
##
## app/views/edit_pane.nim — PLAT-16. The Source pane **in Edit mode**.
##
## ## THIS IS A SECOND PANE, AND THAT IS §2.1 CONSEQUENCE 1 RATHER THAN A
## ## DUPLICATION
##
## CodeTracer-TUI-Edit-Mode.md §2.1: *"**Edit mode does not use `SourceVM`.**
## It is a read-only window over a possibly-remote, revision-identified
## artifact. An editor needs a whole mutable buffer with undo. Reusing
## `SourceVM` would mean adding mutation to the type whose entire purpose is to
## serve a revision faithfully."*
##
## So `SourcePaneModel` is not reused either: its `heldLines` IS the window
## contract, its `firstHeldLine` exists because a line outside the window is a
## REQUEST, and neither is true of a file the user has open in an editor. A
## model with `heldLines` covering the whole file would be a window-shaped type
## carrying something that is not a window, and the next reader would have to
## work out which of its invariants still hold.
##
## ## WHAT *IS* REUSED, AND IT IS THE PART THE SPECIFICATION NAMES
##
## §3: *"that widget bound to a working-tree buffer, with the gutter reused
## from Debug mode minus the execution pointer (there is no execution).
## Breakpoint markers stay."*
##
##   * **The gutter** is `views/gutter.gutterRow`, the same function, with
##     `isExecutionLine` and `isInspectionLine` false on every line. The
##     pointer FIELD is still three cells wide (`NoPointerGlyph`), so the code
##     column sits at the same screen x in both modes and a mode switch does
##     not slide the text sideways. `test_edit_mode_source.nim` asserts that
##     equality across the switch.
##   * **The syntax highlighter** is `app/syntax/highlighter`, the same
##     tree-sitter path the Debug pane uses.
##   * **The marks** are the same `GutterMark` values from the same point list.
##
## ## THE NUMBER COLUMN'S STYLE IS SUPPLIED, NOT DERIVED FROM A PROVENANCE
##
## `gutterRow` tints the number field from `GutterProvenance` when no style is
## given. Edit mode gives one. §2's table: *"working tree is the subject;
## provenance is not a concept"* — so answering `gpUnverified` here would print
## a yellow "this might not be what ran" tint over a file the user is editing
## on purpose, which is a true statement about a recording and a false one
## about an editor. A fourth `GutterProvenance` value was the alternative and
## was declined: it would have put a value meaning "not applicable" into an
## enum every other consumer reads as a three-way answer.
##
## ## A PURE FUNCTION OF A VALUE, exactly as `source_pane.nim` is
##
## `app/edit_binding.nim` owns the editing document and produces one of these
## per frame. Nothing here mutates a buffer, and nothing here knows a widget
## exists — which is what lets the whole pane be asserted with no editor and no
## terminal.
##
## *This sentence read "owns the `TextAreaWidget`" until the editing core
## landed, and by then that module held no widget at all — a claim in a comment
## is a claim nothing re-takes. The second half was true the whole time and is
## more true now: there is no widget on this front-end's editing path.*

import ../layout/profile
import ../syntax/highlighter
import ./gutter
# `source_pane` is imported for ONE symbol — `tokenStyle`, the nine-colour
# token palette §3.3.2 specifies. Edit mode and Debug mode must colour Nim's
# `proc` keyword identically or a mode switch would repaint the file; one
# palette is how that is guaranteed rather than checked.
import ./source_pane
import ./styled_row
import ./scrubber_track
import ./wrap_rows
from codetracer_embed import HorizontalView, setViewport, overflows, barModel,
  EditorDiagnostic, BuildProblemLine, BuildLineSeverity, blsError, blsWarning,
  blsInfo, blsNone, diagnosticsForFile, gutterSeverity, gutterIcon, hoverText
import std/unicode

export gutter, styled_row, highlighter, profile

type
  EditToolbarItem* = object
    ## One item of a read-only virtual document's toolbar row (a CI log's:
    ## `viewmodels/ci_log_toolbar`, projected by the host). A value: the
    ## words and what a press on them names.
    id*: string
      ## What a press on the item names (the host's control id); "" for a
      ## badge, which a press does nothing on.
    text*: string
    emphasis*: bool
      ## Drawn in the notification colour (the Live badge).

  EditPaneModel* = object
    ## Everything the edit pane shows, as a value.
    path*: string
      ## The WORKING-TREE path of the open file. Absolute or project-relative
      ## as the host resolved it; the pane shows the basename.
    sourceStatement*: string
      ## §2's Requirement: *"The Source pane states which mode's source it is
      ## showing, **always**."* Filled from
      ## `product_mode.sourceStatementFor(pmEdit)` by the binding, never
      ## spelled here — a second copy of that sentence in a view is a second
      ## thing that can disagree with the core's answer.
    lines*: seq[string]
      ## The file's lines from `linesFrom` on — the WHOLE FILE when
      ## `totalLines` is 0 (a model built from a string, as the suites do),
      ## and only the rows the pane can draw when the binding fills it.
      ##
      ## A WINDOW SINCE 2026-09-23, and measured: splitting a 24,000-line
      ## buffer into a `seq[string]` for every frame cost ~65 ms on its own,
      ## and `runtime.sourcePaneRows` builds this model too, so a keystroke
      ## paid it twice before a byte was painted. The pane draws a screen; the
      ## model now holds one.
    linesFrom*: int
      ## 1-based line number of `lines[0]`; `0` means `1`.
    totalLines*: int
      ## How many lines the file has; `0` means `lines.len` (the whole file
      ## is in `lines`).
    viewportTop*: int
      ## 1-based first line shown.
    caretLine*: int
      ## 1-based line the caret is on, or 0 for none.
    caretColumn*: int
      ## 0-based grapheme-cluster column of the caret within its line.
    caretBlock*: bool
      ## The caret is a BLOCK over the character (overwrite mode, or a modal
      ## keymap's normal mode) rather than the thin bar of inserting — the
      ## shape the host gives the terminal's cursor (`caretShape`).
    selectionActive*: bool
    selected*: seq[tuple[line, fromColumn, toColumn: int]]
    hintLine*: int
      ## The line whose empty glyph cell the pointer is over (gesture 7a).
    extraCarets*: seq[tuple[line, column: int]]
      ## The other cursors, 1-based display columns (Alt+click, MC.4).
      ## PLAT-70 Part C: the selection's cells (`editing_core.selectionCells`),
      ## drawn on the selection ground as the Debug-mode source pane draws
      ## them — a find match is selected, and must be seen to be.
    findMarks*: seq[tuple[line, fromColumn, toColumn: int; current: bool]]
      ## PLAT-70 Part C: the find session's matches on the drawn lines
      ## (`source_pane.SourcePaneModel.findMarks`' meaning).
    dirty*: bool
      ## Whether the buffer differs from what was loaded. Shown in the title as
      ## a marker, because Mode-Transitions.md §5 requires an unsaved buffer to
      ## SURVIVE a mode switch and a user cannot be expected to remember which
      ## of two files they have not written.
    marks*: seq[(int, GutterMark)]
    language*: string
      ## The grammar id for the highlighter, derived by the binding from the
      ## file extension.
    spans*: seq[seq[SyntaxSpan]]
      ## PLAT-29. The syntax spans to draw, for the lines from `spansFrom` on,
      ## as the ASYNCHRONOUS producer left them
      ## (`syntax/highlight_producer.spansForWindow`): the current parse, or
      ## the lines reconciliation let through, or none. When `spansProvided`
      ## this pane draws exactly these and PARSES NOTHING — §11: the render
      ## path does not wait on a parse.
    spansFrom*: int
    spansProvided*: bool
    hview*: HorizontalView
      ## PLAT-70 (Horizontal-Overflow.md §4): the editor's horizontal view —
      ## the buffer's, after the runtime's caret-follow. The code is drawn
      ## from `hview.leftCol`; the bar is drawn while the content overflows.
    caretViewColumn*: int
      ## The caret's 0-based view column (`editing_core.caretViewColumn`):
      ## the bar's mark (§4.2).
    overflowMarkers*: bool
      ## `view.overflow-markers` (§4.6): the `‹` / `›` per row.
    diagnostics*: seq[EditorDiagnostic]
      ## Build-Output-Pane.md §3.9: the build's diagnostics in this file
      ## (`editor_diagnostics.diagnosticsForFile`, from the Problems pane's
      ## rows) — each span underlined in its severity's colour, the most
      ## severe one's icon in the gutter's pointer field (Edit mode has no
      ## execution pointer, so the field is free), the messages on hover.
    wrapMode*: WordWrapMode
    wrapColumn*: int
      ## Soft word wrap (`viewmodels/word_wrap_setting`): the file's mode and
      ## the configured column. The pane resolves the row width against its
      ## own code width (`editWrapColumns`); `wwmOff` draws one line per row,
      ## exactly as before.
    wrapPolicy*: ColumnPolicy
      ## The editing document's column policy, so the pane breaks rows where
      ## the core's display motions do.
    lineNumbers*: LineNumbersMode
      ## `editor.lineNumbers` (`editor_display.lineNumberLabel`).
    renderWhitespace*: RenderWhitespace
      ## `editor.renderWhitespace` (`editor_display.whitespaceMarks`).
    bracketCells*: seq[tuple[line, column: int]]
      ## The matching-bracket highlight's two brackets, 1-based line and view
      ## column (`editor_display.bracketHighlight`), boxed.
    occurrences*: seq[tuple[line, fromColumn, toColumn: int]]
      ## The occurrence highlight's ranges (`editor_display.occurrenceRanges`),
      ## 1-based view columns `[from, to)`.
    toolbar*: seq[EditToolbarItem]
      ## A CI log's toolbar, the desktop's `.ci-virtual-log-toolbar` above
      ## its lines (`isonim_ci_log_tab_view.renderCiLogTab`): drawn on the
      ## pane's first row under the title, and the lines start one row lower
      ## (`headRows`). Empty for every other document, which draws as before.

  EditPaneScreen* = object
    ## One painted pane, plus the counts a test asserts on. Same shape as
    ## `SourcePaneScreen` so a cross-mode assertion compares like with like.
    rows*: seq[StyledRow]
    area*: CellArea
    gutterWidth*: int
    codeWidth*: int
    renderedLines*: int
      ## Source lines this frame actually drew.
    caretRow*: int
      ## Screen row the caret landed on, or -1 when it is off screen. Reported
      ## rather than recomputed by a caller, because the host has to park the
      ## real terminal cursor there and two derivations of one coordinate is
      ## how a cursor ends up one row from the character it is editing.
    caretCol*: int
    barRow*: int
      ## The horizontal bar's row, -1 when the content fits (§4.1).

const
  EditPaneTitle* = "EDIT"
    ## The title's first word, and DELIBERATELY NOT `SOURCE`.
    ##
    ## Mode-Transitions.md §7: *"The mode is legible from the window without
    ## invoking anything. Which panes are present is the primary signal."* The
    ## status line's `[EDIT]` indicator is one signal and the pane's own title
    ## is the second, and a reader looking at the middle of the screen sees
    ## only the second.

  DirtyMarker* = "[+]"
    ## Vim's own spelling of a modified buffer, for a front-end whose input
    ## model is Vim's.
  CleanMarker* = ""

  EditLineNumberStyle* = CellStyle(role: srLineNumber)
    ## Deliberately the SAME cells as `gutter.VerifiedLineNumberStyle`.
    ##
    ## Not an oversight and not a reuse of the constant: the two say different
    ## things that happen to look the same. "This is the recording's own copy"
    ## and "this is the file you are editing" are both states in which the text
    ## on screen is exactly what it claims to be, and neither warrants the
    ## warning tint. Naming it separately is what lets one change without the
    ## other.

  EditCaretLineBackground* = srSurfaceCurrentLine
    ## The caret's row, tinted as a whole. Debug mode tints the execution
    ## line; Edit mode has no execution, so the row worth tinting is the one
    ## the user is typing on.

  EditTitleStyle* = CellStyle(role: srModeEdit, bold: true)
  EditPathStyle* = CellStyle(role: srChromeText)
  EditDirtyStyle* = CellStyle(role: srChromeNotification, bold: true)
  EditStatementStyle* = CellStyle(role: srChromeMuted, italic: true)
  EditRuleStyle* = CellStyle(role: srBorderPane)
  EditToolbarBadgeStyle = CellStyle(role: srChromeMuted)
  EditToolbarLiveStyle = CellStyle(role: srChromeNotification, bold: true)
  EditToolbarControlStyle = CellStyle(role: srChromeText)
  EditPaneRule = canonical(grDividerH)

proc initEditPaneModel*(path = ""; sourceStatement = "";
                        lines: seq[string] = @[]; viewportTop = 1;
                        caretLine = 0; caretColumn = 0;
                        selectionActive = false; dirty = false;
                        marks: seq[(int, GutterMark)] = @[];
                        language = ""): EditPaneModel =
  EditPaneModel(path: path, sourceStatement: sourceStatement, lines: lines,
                viewportTop: viewportTop, caretLine: caretLine,
                caretColumn: caretColumn, selectionActive: selectionActive,
                dirty: dirty, marks: marks, language: language)

proc isEmpty*(model: EditPaneModel): bool =
  ## Whether the pane has a file at all. An Edit-mode session with no file open
  ## is an ordinary state — the user has just opened a project — and it is
  ## distinct from a file that is empty.
  model.path.len == 0

proc lineCount*(model: EditPaneModel): int =
  if model.totalLines > 0: model.totalLines else: model.lines.len

proc lineAt*(model: EditPaneModel; line: int): string =
  ## The text of a 1-based line, or "" for one outside what the model holds.
  let idx = line - max(1, model.linesFrom)
  if idx < 0 or idx >= model.lines.len: "" else: model.lines[idx]

proc markFor*(model: EditPaneModel; line: int): GutterMark =
  ## The gutter mark on `line`. LAST DECLARATION WINS, the same rule
  ## `source_pane.markFor` states and for the same reason: a line carrying both
  ## a breakpoint and a tracepoint has one cell, and `●` is the one that stops.
  result = gmNone
  for (line2, mark) in model.marks:
    if line2 == line:
      result = mark

type
  EditPaneHit* = object
    ## What a press on the Edit pane is on (`sourceClickTargetAt`'s twin).
    line*: int
    gutterCell*: int
      ## -1 off the gutter.
    gutterWidth*: int
    column*: int
      ## 1-based view column of the text, 0 on the gutter.
    pixelColumn*: float

proc headRows*(model: EditPaneModel): int =
  ## The rows above the lines: the title, and the toolbar when the document
  ## has one. Every read-back below counts them through this.
  if model.toolbar.len > 0: 2 else: 1

proc paneNumberWidth*(model: EditPaneModel): int =
  ## The gutter's number field: none while `editor.lineNumbers` is off.
  if not showsLineNumbers(model.lineNumbers): 0
  else: gutterNumberWidth(max(1, model.lineCount))

proc paneGutterWidth*(model: EditPaneModel): int =
  gutterWidth(model.paneNumberWidth)

proc editWrapColumns*(model: EditPaneModel; area: CellArea): int =
  ## The view columns a display row holds in the pane painted into `area`
  ## (0: the file does not wrap).
  wrapColumnsFor(model.wrapMode, max(0, area.width - paneGutterWidth(model)),
                 model.wrapColumn)

proc editRowText(model: EditPaneModel): RowText =
  let m = model
  result = proc(line: int): tuple[held: bool; text: string] =
    (true, m.lineAt(line))

proc editRowPlan*(model: EditPaneModel; area: CellArea): seq[PaneRow] =
  ## The body rows of a WRAPPING pane (`wrap_rows`); empty when the file does
  ## not wrap. The painter and both read-backs walk it.
  let cols = model.editWrapColumns(area)
  if cols <= 0 or area.height <= model.headRows:
    return @[]
  planPaneRows(model.viewportTop, model.lineCount, area.height - model.headRows,
               cols,
               model.wrapPolicy, model.editRowText, model.caretLine,
               (if model.caretLine > 0: model.caretViewColumn else: -1))

proc attachDiagnostics*(model: var EditPaneModel;
                        rows: openArray[BuildProblemLine];
                        workingDirectory, projectDir: string) =
  ## The build's diagnostics that name this pane's file (§3.9). A row's path
  ## resolves against the build's working directory, the pane's against the
  ## project folder.
  if model.path.len == 0 or rows.len == 0:
    model.diagnostics = @[]
    return
  let m = model
  model.diagnostics = diagnosticsForFile(rows, workingDirectory, m.path,
                                         projectDir,
                                         proc(line: int): string = m.lineAt(line))

const
  DiagnosticErrorStyle* = CellStyle(role: srChromeError, underline: true)
  DiagnosticWarningStyle* = CellStyle(role: srChromeNotification,
                                      underline: true)
  DiagnosticInfoStyle* = CellStyle(role: srChromeInfo, underline: true)
    ## A squiggle: the span underlined, in the Problems pane's severity roles
    ## (`problems_pane.ProblemsErrorStyle` …) — a terminal has no wavy line
    ## of its own colour, so the text takes the colour and the underline.

proc diagnosticStyle*(s: BuildLineSeverity): CellStyle =
  case s
  of blsError: DiagnosticErrorStyle
  of blsWarning: DiagnosticWarningStyle
  of blsInfo, blsNone: DiagnosticInfoStyle

proc diagnosticCells*(text: string; d: EditorDiagnostic;
                      policy = DefaultColumnPolicy): tuple[fromCell,
                                                           toCell: int] =
  ## The diagnostic's span as 1-based cell columns of its line, `[from, to)`,
  ## in the columns the line is drawn in (tabs expanded at `policy`).
  let runes = text.toRunes
  let a = clamp(d.fromColumn, 0, runes.len)
  let b = clamp(d.toColumn, a, runes.len)
  let before = cellWidthOf(expandTabs($runes[0 ..< a], policy))
  let upto = cellWidthOf(expandTabs($runes[0 ..< b], policy))
  (before + 1, max(before + 2, upto + 1))

proc diagnosticHoverAt*(model: EditPaneModel; area: CellArea;
                        row, col: int): tuple[line: int; text: string] =
  ## §3.9's hover: the messages of the diagnostics whose underlined span is
  ## drawn at `(row, col)` of the pane painted into `area` (`hoverText`'s
  ## wording), "" over anything else.
  if model.diagnostics.len == 0 or row < area.row + model.headRows or
     row >= area.row + area.height:
    return (0, "")
  let plan = model.editRowPlan(area)
  var line = model.viewportTop + (row - area.row - model.headRows)
  let codeCol = area.col + paneGutterWidth(model)
  if col < codeCol or col >= area.col + area.width:
    return (0, "")
  var view = model.hview
  view.setViewport(max(0, area.width - paneGutterWidth(model)))
  var cell = col - codeCol + 1 + view.leftCol
  if plan.len > 0:
    let pr = plan[row - area.row - model.headRows]
    line = pr.line
    cell = col - codeCol + 1 + pr.viewStart
  let raw = model.lineAt(line)
  var hit: seq[EditorDiagnostic]
  for d in model.diagnostics:
    if d.line == line:
      let (a, b) = diagnosticCells(raw, d, model.wrapPolicy)
      if cell >= a and cell < b:
        hit.add d
  (line, hoverText(hit, line))

# `pathBaseName` IS `styled_row`'s, NOT A SECOND ONE. The first draft of this
# module declared its own and `test_call_stack_navigation.nim` went red with
# `ambiguous call` — which is the import graph saying, correctly, that two
# procedures answering one question is one too many. Both modules are
# re-exported by `shell.nim`, so a consumer would have had to qualify a call
# that has exactly one right answer.

proc titleRowSpans*(model: EditPaneModel; width: int;
                    glyphs = DefaultGlyphs): StyledRow =
  ## The title row as styled spans, exactly `width` cells wide.
  ##
  ## FOUR FIELDS AND THE THIRD IS THE REQUIREMENT: `EDIT`, the basename, the
  ## dirty marker, and `model.sourceStatement`. §2's Requirement asks the pane
  ## to state which mode's source it is showing ALWAYS, and this is where it
  ## says it. When the terminal is too narrow the statement is what goes first,
  ## which is `truncateToCells` doing the deciding rather than a branch here —
  ## the path and the dirty marker are what a user needs to not lose work.
  result = @[]
  if width <= 0:
    return
  var parts: seq[StyledSpan] = @[]
  parts.add StyledSpan(text: EditPaneTitle, style: EditTitleStyle)
  let base = pathBaseName(model.path)
  if base.len > 0:
    parts.add StyledSpan(text: " " & base, style: EditPathStyle)
  if model.dirty:
    parts.add StyledSpan(text: " " & DirtyMarker, style: EditDirtyStyle)
  if model.sourceStatement.len > 0:
    parts.add StyledSpan(text: " — " & model.sourceStatement,
                         style: EditStatementStyle)
  var used = 0
  for part in parts:
    if used >= width:
      break
    let fitted = truncateToCells(part.text, width - used)
    if fitted.len == 0:
      continue
    result.add StyledSpan(text: fitted, style: part.style)
    used += cellWidthOf(fitted)
  if used < width:
    result.add StyledSpan(text: " ", style: DefaultCellStyle)
    inc used
  if used < width:
    result.add StyledSpan(text: repeatGlyph(glyphs.glyph(grDividerH), width - used),
                          style: EditRuleStyle)

proc titleRowText*(model: EditPaneModel; width: int): string =
  rowText(titleRowSpans(model, width))

proc toolbarCells(model: EditPaneModel; width: int):
    seq[tuple[span: StyledSpan; id: string; col: int]] =
  ## The toolbar row's items as drawn, each with the cell it starts at
  ## (from the pane's left) and what a press on it names: a badge in its
  ## own words, a control in brackets, one space apart. Cut at `width`, as
  ## the title row is: what does not fit is not drawn and cannot be pressed.
  var used = 0
  for item in model.toolbar:
    if used >= width:
      break
    if used > 0:
      inc used                                  # the space between items
      if used >= width:
        break
    let words = if item.id.len > 0: "[" & item.text & "]" else: item.text
    let style =
      if item.id.len > 0: EditToolbarControlStyle
      elif item.emphasis: EditToolbarLiveStyle
      else: EditToolbarBadgeStyle
    let fitted = truncateToCells(words, width - used)
    if fitted.len == 0:
      break
    result.add (StyledSpan(text: fitted, style: style), item.id, used)
    used += cellWidthOf(fitted)

proc toolbarRowSpans(model: EditPaneModel; width: int): StyledRow =
  ## The toolbar row as styled spans, exactly `width` cells wide.
  result = @[]
  if width <= 0:
    return
  var used = 0
  for cell in toolbarCells(model, width):
    if cell.col > used:
      result.add StyledSpan(text: repeatGlyph(" ", cell.col - used),
                            style: DefaultCellStyle)
      used = cell.col
    result.add cell.span
    used += cellWidthOf(cell.span.text)
  if used < width:
    result.add StyledSpan(text: repeatGlyph(" ", width - used),
                          style: DefaultCellStyle)

proc toolbarItemAt*(model: EditPaneModel; area: CellArea; row, col: int): string =
  ## What a press at `(row, col)` on the pane painted into `area` names on
  ## its toolbar row — a control's id — or "" (off the row, between items,
  ## on a badge, or a document with no toolbar). Read back by the painter's
  ## own arithmetic (`toolbarCells`).
  if model.toolbar.len == 0 or area.height <= 1 or row != area.row + 1 or
     col < area.col or col >= area.col + area.width:
    return ""
  let at = col - area.col
  for cell in toolbarCells(model, area.width):
    if at >= cell.col and at < cell.col + cellWidthOf(cell.span.text):
      return cell.id
  ""

proc editBarOf*(model: EditPaneModel; area: CellArea):
    tuple[shown: bool; row, left, cols: int; view: HorizontalView] =
  ## PLAT-70: where `paintEditPane` draws the horizontal bar in `area`, and
  ## the view it is drawn over — what a press on it is hit-tested against.
  let gw = paneGutterWidth(model)
  let codeW = max(0, area.width - gw)
  var view = model.hview
  view.setViewport(codeW)
  # Soft wrap: no line overflows, so there is no bar and nothing scrolled.
  let wraps = wrapColumnsFor(model.wrapMode, codeW, model.wrapColumn) > 0
  if wraps: view.leftCol = 0
  (shown: view.overflows and area.height >= model.headRows + 2 and not wraps,
   row: area.row + area.height - 1, left: area.col + gw, cols: codeW,
   view: view)

proc editPaneHitAt*(model: EditPaneModel; area: CellArea; row, col: int): EditPaneHit =
  ## A press at `(row, col)` on the pane `paintEditPane` paints into `area`, read
  ## back by the same arithmetic. Line 0 for the title row, the toolbar row,
  ## the horizontal bar, or below the file.
  result = EditPaneHit(gutterCell: -1)
  if area.width <= 0 or area.height <= model.headRows or
     row < area.row + model.headRows or
     row >= area.row + area.height or col < area.col or
     col >= area.col + area.width:
    return
  let bar = model.editBarOf(area)
  if bar.shown and row == bar.row:
    return
  let plan = model.editRowPlan(area)
  var line = model.viewportTop + (row - area.row - model.headRows)
  var rowLeft = bar.view.leftCol
  var pr = PaneRow(rows: 1)
  if plan.len > 0:
    pr = plan[row - area.row - model.headRows]
    line = pr.line
    rowLeft = pr.viewStart
  if line < 1 or line > model.lineCount:
    return
  let gw = paneGutterWidth(model)
  result.line = line
  result.gutterWidth = gw
  result.pixelColumn = float(area.col + gw - rowLeft)
  if col < area.col + gw:
    # A continuation row's gutter is the line's.
    result.gutterCell = col - area.col
  else:
    result.column = col - area.col - gw + 1 + rowLeft
    if plan.len > 0 and not pr.isLast:
      # A press past a continued row's text lands on the row's last
      # character, not on the next row's first.
      result.column = min(result.column, max(pr.viewStart + 1, pr.viewEnd))

proc paintEditPane*(g: var StyledGrid; area: CellArea; model: EditPaneModel;
                    cache: HighlighterCache = nil): EditPaneScreen =
  ## Paint the pane into `area` of `g`, and report what it painted.
  result = EditPaneScreen(rows: @[], area: area, gutterWidth: 0, codeWidth: 0,
                          renderedLines: 0, caretRow: -1, caretCol: -1,
                          barRow: -1)
  if area.width <= 0 or area.height <= 0:
    return

  let gw = paneGutterWidth(model)
  let numberWidth = model.paneNumberWidth
  result.gutterWidth = gw
  result.codeWidth = max(0, area.width - gw)

  # Row 0 is the title; the body starts at row 1. Same split as the Debug pane,
  # so the two modes' first code row is the same screen row.
  var at = area.row
  var titleSpans = titleRowSpans(model, area.width, g.glyphs)
  var x = area.col
  for span in titleSpans:
    g.paint(at, x, span.text, span.style)
    x += cellWidthOf(span.text)
  result.rows.add titleSpans
  inc at
  # A CI log's toolbar, under the title: the lines start below it.
  if model.toolbar.len > 0 and area.height > 1:
    x = area.col
    let toolbarSpans = toolbarRowSpans(model, area.width)
    for span in toolbarSpans:
      g.paint(at, x, span.text, span.style)
      x += cellWidthOf(span.text)
    result.rows.add toolbarSpans
    inc at

  let codeW = result.codeWidth
  # PLAT-70: THE HORIZONTAL VIEW, at this pane's code width. The bar takes the
  # pane's last row only while the content overflows (§4.7).
  let bar = model.editBarOf(area)
  let view = bar.view
  let bodyRows = area.height - model.headRows - (if bar.shown: 1 else: 0)
  if bodyRows <= 0:
    return
  let left = view.leftCol

  # WITH SPANS PROVIDED (the product path, since PLAT-29) NOTHING IS PARSED
  # HERE: the producer ran off the render path and the model carries what it
  # left. Without them — a pane drawn from a model somebody built by hand —
  # the window is parsed the way it always was, below.
  #
  # THE VISIBLE WINDOW ONLY IS PARSED, even though the model holds the whole
  # file. `highlightWindow` is the same entry point the Debug pane uses and it
  # takes a window; handing it a ten-thousand-line buffer on every frame would
  # make an editor's scroll cost grow with the file rather than with the
  # screen. The whole file is in the MODEL because an editor needs it; it is
  # not in the PARSE because a frame does not.
  var window: seq[string] = @[]
  let firstVisible = max(1, model.viewportTop)
  if not model.spansProvided:
    for i in 0 ..< bodyRows:
      let line = firstVisible + i
      if line >= 1 and line <= model.lineCount:
        window.add model.lineAt(line)
  # The cells are counted at the tab size the text is drawn at (a model
  # built by hand carries no policy: the default).
  let tab = if model.wrapPolicy.tabSize > 0: model.wrapPolicy.tabSize
            else: DefaultColumnPolicy.tabSize
  let file =
    if model.spansProvided:
      FileHighlight(mode: hmNone, firstLine: model.spansFrom,
                    lines: model.spans)
    elif cache.isNil:
      highlightWindow(model.path, firstVisible, window,
                      tabSize = tab)
    else:
      cache.highlight(model.path, 0, "", firstVisible, window,
                      tabSize = tab)

  # SOFT WRAP: the rows to draw, from the plan every read-back walks
  # (`editRowPlan`); unwrapped, one row per line from the top, as always.
  let plan = model.editRowPlan(area)
  let wrapped = plan.len > 0
  for i in 0 ..< bodyRows:
    let pr = if wrapped: plan[i]
             else: PaneRow(line: model.viewportTop + i, k: 0, rows: 1)
    let line = if wrapped and pr.line == 0: model.lineCount + 1 else: pr.line
    let row = at + i
    # The columns this row's cells start at: the view's left column, or the
    # row's own first column under wrap. A band reaches the row's end only.
    let rowLeft = if wrapped: pr.viewStart else: left
    let bandW = if wrapped: pr.bandWidth(codeW) else: codeW
    if line < 1 or line > model.lineCount:
      # PAST THE END OF THE FILE. Blank, and blank is CORRECT here in a way it
      # never is in the Debug pane: `source_pane.nim` refuses to render a blank
      # for a line it does not hold because a blank is indistinguishable from a
      # file of blank lines, but this model HOLDS THE WHOLE FILE, so "there is
      # no line 412" is a fact rather than a gap.
      result.rows.add @[]
      continue

    if pr.k > 0:
      # A continuation row: no number, no mark — the line's are on its first
      # row (Editor-Word-Wrap.md §4.5).
      result.rows.add @[]
    else:
      var spec = initGutterLineSpec(
        line = line, numberWidth = numberWidth, mark = markFor(model, line),
        numberText = lineNumberLabel(model.lineNumbers, line, model.caretLine),
        isExecutionLine = false, numberStyle = EditLineNumberStyle)
      spec.hinted = line == model.hintLine
      # THE EXECUTION POINTER IS NOT DRAWN, and the flags above are how: both
      # cursors are false on every line, so `gutterRow` emits `NoPointerGlyph`
      # and the three cells stay reserved. §3: "the gutter reused from Debug mode
      # minus the execution pointer (there is no execution)."
      spec.isInspectionLine = false
      let gutterSpans = gutterRow(spec, g.glyphs)
      var gx = area.col
      for span in gutterSpans:
        if gx >= area.col + gw:
          break
        let room = area.col + gw - gx
        let fitted = truncateToCells(span.text, room)
        g.paint(row, gx, fitted, span.style)
        gx += cellWidthOf(fitted)
      result.rows.add gutterSpans

    let limit = area.col + area.width
    if codeW > 0:
      let codeCol = area.col + gw
      let raw = model.lineAt(line)
      # THE LINE AS DRAWN: tabs expanded to the tab stops the editing core
      # measures by (`wrap.expandTabs`), so the caret, the selection cells
      # and the spans — all stated in those columns — land on what is shown.
      let drawnLine = expandTabs(raw, model.wrapPolicy)
      let text =
        if wrapped: rowCellsText(raw, pr, model.wrapPolicy, codeW)
        else: cellSlice(drawnLine, left, left + codeW)
      g.paint(row, codeCol, text, DefaultCellStyle)
      let shown = cellWidthOf(text)
      for span in file.spansForLine(line):
        if span.class == tcPlain:
          continue
        let lo = codeCol + max(0, span.startCell - rowLeft)
        let hi = min(codeCol + min(shown, span.endCell - rowLeft), limit)
        if hi <= lo:
          continue
        let style = tokenStyle(span.class)
        g.restyle(row, lo, hi - lo,
                  proc(s: CellStyle): CellStyle =
                    var out2 = style
                    out2.surface = s.surface
                    out2)
      if model.overflowMarkers and not wrapped:
        paintOverflowMarkers(g, row, codeCol, cellWidthOf(drawnLine), view)
    if pr.k == 0:
      inc result.renderedLines

    if line == model.caretLine:
      # THE CARET'S ROW IS TINTED AS A WHOLE, gutter included, on exactly the
      # rule `source_pane.nim` applies to the execution line: the highlight is
      # a property of the row rather than of the text, so it is applied after
      # both the gutter and the highlighter have chosen their foregrounds.
      g.restyle(row, area.col, area.width,
                proc(s: CellStyle): CellStyle =
                  var out2 = s
                  out2.surface = EditCaretLineBackground
                  out2)
      # The caret's cell is the gutter plus its column less the view's left
      # column, clamped into the pane. Clamped rather than allowed to run
      # out: a caret past the right edge would park the terminal's real
      # cursor in the NEXT pane. A caret the wheel or the bar scrolled out of
      # view (§4.5: only the caret moves the view) is not parked at all.
      # In VIEW columns, as `left` is: a tab or a wide glyph before the caret
      # takes more than one cell. (`caretViewColumn` is the binding's; a model
      # that set only the cluster column is read by it.)
      let caretView =
        if model.caretViewColumn > 0 or model.caretColumn == 0:
          model.caretViewColumn
        else: model.caretColumn
      let caretCell = caretView - rowLeft
      if wrapped:
        if pr.holds(caretView):
          result.caretRow = row
          result.caretCol = min(area.col + gw + caretCell, limit - 1)
      elif caretCell >= 0 and (caretCell < codeW or not view.overflows):
        result.caretRow = row
        result.caretCol = min(area.col + gw + caretCell, limit - 1)
    # §3.9: THE BUILD'S DIAGNOSTICS on this line — the gutter's icon in the
    # pointer field, each span underlined in its severity's colour.
    let sev = gutterSeverity(model.diagnostics, line)
    if sev != blsNone and pr.k == 0:
      let pointerCol = area.col + GutterMarkCells + numberWidth +
                       GutterGapCells + 1
      if pointerCol < area.col + gw:
        g.paint(row, pointerCol, gutterIcon(model.diagnostics, line),
                CellStyle(role: diagnosticStyle(sev).role))
    if sev != blsNone:
      if codeW > 0:
        let codeCol = area.col + gw
        let raw = model.lineAt(line)
        # The most severe painted last, so it is the one seen where two
        # spans meet (gcc's error and its note on one identifier).
        for want in [blsInfo, blsWarning, blsError]:
          for d in model.diagnostics:
            if d.line != line or d.severity != want:
              continue
            let (a, b) = diagnosticCells(raw, d, model.wrapPolicy)
            let first = max(1, a - rowLeft)
            let last = min(bandW + 1, b - rowLeft)
            if last > first:
              let st = diagnosticStyle(d.severity)
              g.restyle(row, codeCol + first - 1, last - first,
                        proc(s: CellStyle): CellStyle =
                          var o = s
                          o.role = st.role
                          o.fg = ""
                          o.underline = true
                          o)
    if codeW > 0:
      # PLAT-70 Part C: the selection, then the find highlights over it —
      # after the caret row's tint, which they sit on.
      let codeCol = area.col + gw
      for sel in model.selected:
        if sel.line == line:
          paintCellBand(g, row, codeCol, bandW, rowLeft, sel.fromColumn,
                        sel.toColumn, srSurfaceSelection)
      for m in model.findMarks:
        if m.line == line:
          paintCellBand(g, row, codeCol, bandW, rowLeft, m.fromColumn,
                        m.toColumn,
                        (if m.current: srSurfaceFindMatchCurrent
                         else: srSurfaceFindMatch))
      # The editor's display marks (`editor_display`): occurrences of the
      # word at the caret, the matching brackets, and rendered whitespace.
      for o in model.occurrences:
        if o.line == line:
          paintCellMark(g, row, codeCol, bandW, rowLeft, o.fromColumn,
                        o.toColumn, bold = not OccurrenceUnderlined,
                        underline = OccurrenceUnderlined)
      for b in model.bracketCells:
        if b.line == line:
          paintCellMark(g, row, codeCol, bandW, rowLeft, b.column,
                        b.column + 1, bold = BracketMatchBold,
                        underline = BracketMatchUnderlined)
      if model.renderWhitespace != rwNone:
        let marks = whitespaceMarks(model.lineAt(line), model.wrapPolicy,
                                    model.renderWhitespace,
                                    selectedColumnsOn(model.selected, line))
        paintWhitespaceMarks(g, row, codeCol, bandW, rowLeft, marks)
  if bar.shown:
    # §4.7: the last row, one cell high, over the code columns; the gutter's
    # cells of the row are left to the editor's ground.
    result.barRow = bar.row
    paintHorizontalBar(g, bar.row, bar.left, bar.cols,
                       view.barModel(model.caretViewColumn))
