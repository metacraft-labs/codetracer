## LAYER RULE — `src/frontend/tui/app/` is the SDK-CONSUMING half of the TUI.
## See `app/cli.nim`'s header for the rule and
## `src/frontend/tui/tests/test_tui_facade_boundary.nim` for the walk that
## enforces it.
##
## app/views/styled_row.nim — CTUI-5. A screen row that carries STYLE, and the
## one place that knows how to hand such a row to the compositor.
##
## ## Why CTUI-5 needed this and CTUI-3 did not
##
## CTUI-3's shell paints `height` strings of exactly `width` cells and emits one
## `div` per row. A string cannot say that column 4 is a red breakpoint dot and
## column 9 is a green string literal, and CTUI-5's whole subject — the gutter's
## `●`/`○`/`◆`, the execution pointer's accent, tree-sitter token classes, the
## heatmap's flame spectrum — is per-CELL style. So the grid the shell paints
## into gains a style per cell, and a row becomes a run-length encoded sequence
## of `StyledSpan`s rather than one string.
##
## `rowText` is kept and is byte-identical to what CTUI-3's grid produced, so
## every CTUI-3 assertion written against `shellRows` still reads the same
## screen.
##
## ## HOW TWO STYLES LAND ON ONE ROW, measured rather than assumed
##
## `app/views/shell.nim`'s header records that isonim-tui's compositor "does
## NOT put two entries on the same ROW" — `walkLayoutImpl` increments one row
## counter per emitted entry. That is true of a tree of nested BOXES, and it is
## not the whole rule. Read again at `isonim-tui/src/isonim_tui/compositor.nim`
## (the `allText` branch, lines 385-418): a box whose children are ALL TEXT
## NODES and at least one of which carries its own style is emitted as
## **one `LayoutEntry` per child, at adjacent columns, on the same row**, each
## with its own resolved foreground, background and attribute set. That branch
## is what this module targets, and it is why a styled row is built as
##
##     div
##       text "  42 "   (style: line number)
##       text "-->"     (style: pointer accent)
##       text " def "   (style: keyword)
##
## rather than as nested boxes. `paintEntryOnto` clamps an entry's
## `fillBackground` to `[col, col+width)`, so a span with a background — the
## execution line's highlight — masks its own columns and no sibling's.
##
## A row whose spans are ALL unstyled takes the other branch of the same `if`
## and fuses into a single entry, which is exactly CTUI-3's shape. So a screen
## with no source pane on it emits precisely the bytes it emitted before this
## milestone.
##
## ## Views paint ROLES, not colours (PLAT-46)
##
## A cell's `CellStyle` (now in `app/theme/cell_style.nim`, re-exported here)
## carries a `role` — what the text means — and a `surface` — what it sits on —
## and never a colour. `app/theme/degradation.degradeRows` resolves both onto
## the negotiated tier from the design system's tokens. A row handed to the
## compositor WITHOUT going through `degradeRows` (the Tier-1 snapshot apps) is
## resolved by `styledRowNode` at the 16-colour rung in the Dark mode, which is
## what those rows spelled by hand before PLAT-46 — so both tiers of a
## cross-tier comparison still see ANSI indices.
##
## `dim` is deliberately NOT in `CellStyle`. libvterm's cell model has no dim
## bit (`dual_snap.CrossTierExclusions`, `dim-has-no-tier-2-representation`), so
## a muted line number expressed as `dim` would be a style Tier 2 cannot see and
## the cross-tier equality could not check. §3.3.2's "muted styling" is
## `bright_black` here, which both tiers report as indexed colour 8.

import std/[sequtils, strutils, unicode]

import isonim_tui

import ct_docking_layout/layout_model
import headless_app/codetracer_panes

import ../theme/capabilities
import ../theme/palette
import ./glyph_table
import ./scrollbar_frame

export palette, scrollbar_frame, glyph_table
export isonim_tui.AmbiguousWidth

type
  FrameOverlayKind* = enum
    ## PLAT-47: what a frame carries ABOVE its composited cells.
    foTint     ## re-colour the cells of `area` toward the drop tint
    foCaret    ## the same, stronger: an insertion point
    foLabel    ## `text` at `area`'s top-left, drawn over everything

  FrameOverlay* = object
    ## One overlay of a frame, in cells. Applied by the compositor
    ## (`host/terminal_driver.composite`, `isonim_tui/overlay`) after the rows
    ## are composited, so a tint never replaces a glyph and a label is never
    ## tinted.
    kind*: FrameOverlayKind
    row*, col*, width*, height*: int
    text*: string
    style*: CellStyle
      ## A label's style, by role like every painted span.

  StyledSpan* = object
    ## A run of cells sharing one style.
    text*: string
    style*: CellStyle

  StyledRow* = seq[StyledSpan]
    ## One screen row. The concatenation of the spans' text is the row's text.

  StyledCell = object
    rune: string
      ## One cell's text. "" is the ZERO-WIDTH trailing half of a wide glyph —
      ## the same convention `app/views/shell.nim`'s grid uses, kept identical
      ## so a row's cell count is still its column count.
    style: CellStyle

  StyledGrid* = object
    ## A mutable screen of styled cells.
    width*: int
    height*: int
    cells: seq[StyledCell]
    scrollbars*: ScrollbarFrame
      ## PLAT-70 Part H: how this frame's scrollbars are drawn — set by the
      ## shell before the panes paint (`scrollbar_frame`). The zero value
      ## draws every bar at rest.
    painting*: PaneKind
      ## The pane being painted: what a bar drawn now belongs to.
    bars*: seq[BarSpot]
      ## Every scrollbar painted into this grid (`scrollbar_styles.paintBar`).
    glyphs*: GlyphProfile
      ## PLAT-71 (Terminal-Adaptation §6): which column of the glyph table
      ## this frame's chrome is drawn from — set by the shell from the
      ## terminal's profile. The zero value is the extended, narrow screen.
    ambiguous*: AmbiguousWidth
      ## The width policy for East Asian Width `A` (§6.6): how many cells
      ## `paint` gives an ambiguous glyph. Passed explicitly, never read from
      ## a thread-local.

# ---------------------------------------------------------------------------
# The grid
# ---------------------------------------------------------------------------

func cellsOfRune*(r: Rune; ambiguous: AmbiguousWidth): int =
  ## The cells one rune takes in this front-end's grid: its display width
  ## under `ambiguous`, except that a CONTROL character (a tab in a recorded
  ## line) keeps the one cell the grid has always given it. A combining
  ## mark, a joiner or a variation selector takes none.
  let cp = int(r)
  if cp < 0x20 or (cp >= 0x7f and cp <= 0x9f): 1
  else: displayWidth(r, ambiguous)

proc newStyledGrid*(width, height: int): StyledGrid =
  result = StyledGrid(width: max(0, width), height: max(0, height), cells: @[])
  result.cells = newSeq[StyledCell](result.width * result.height)
  for i in 0 ..< result.cells.len:
    result.cells[i] = StyledCell(rune: " ", style: DefaultCellStyle)

proc paint*(g: var StyledGrid; row, col: int; text: string;
            style = DefaultCellStyle) =
  ## Write `text` starting at `(row, col)` in `style`, clipped at the grid's
  ## edges.
  ##
  ## Wide glyphs occupy their first cell and put a ZERO-WIDTH marker in the
  ## second, exactly as CTUI-3's grid does, so a pane that prints a CJK
  ## identifier does not shift every cell after it.
  ##
  ## A style that names no SURFACE keeps the surface already under the cell —
  ## the one the shell filled the region with — so a pane painting its text
  ## never has to know which region it is in.
  if row < 0 or row >= g.height:
    return
  var c = col
  var last = -1
    ## The grid index of the cell this call wrote last.
  for r in runes(text):
    let w = cellsOfRune(r, g.ambiguous)
    if w == 0:
      # A combining mark, a joiner, a variation selector: no cell of its own
      # — it goes WITH THE CELL BEFORE IT, as the compositor carries it
      # (`isonim_tui` `Cell.extra`), so the glyph the text holds is drawn.
      # Counting it would shift every cell after it.
      if last >= 0 and isClusterContinuation(r):
        g.cells[last].rune.add $r
      continue
    if c >= g.width:
      break
    if c >= 0:
      let i = row * g.width + c
      var s = style
      if s.surface == srNone: s.surface = g.cells[i].style.surface
      g.cells[i] = StyledCell(rune: $r, style: s)
      last = i
      if w == 2 and c + 1 < g.width:
        var s2 = style
        if s2.surface == srNone: s2.surface = g.cells[i + 1].style.surface
        g.cells[i + 1] = StyledCell(rune: "", style: s2)
    c += max(1, w)

proc blit*(g: var StyledGrid; src: StyledGrid; row, col: int) =
  ## Copies every cell of `src` onto `g` with its top-left at (`row`, `col`),
  ## clipped to `g`: a drawing made on its own grid (an embedded panel)
  ## placed over the screen.
  for r in 0 ..< src.height:
    let gr = row + r
    if gr < 0 or gr >= g.height: continue
    for c in 0 ..< src.width:
      let gc = col + c
      if gc < 0 or gc >= g.width: continue
      g.cells[gr * g.width + gc] = src.cells[r * src.width + c]

proc newStyledGridLike*(g: StyledGrid; width, height: int): StyledGrid =
  ## A scratch grid that draws as `g` does: the same glyph profile and width
  ## policy (PLAT-71), for a pane that composes a table off-screen first.
  result = newStyledGrid(width, height)
  result.glyphs = g.glyphs
  result.ambiguous = g.ambiguous
  result.scrollbars = g.scrollbars
  result.painting = g.painting

proc fillSurface*(g: var StyledGrid; row, col, width, height: int;
                  surface: SemanticRole) =
  ## Put `surface` under every cell of a rectangle, leaving runes and every
  ## other part of the style alone. PLAT-46 deliverable 4: the shell calls this
  ## for the header, each pane body, the editor, tab strips and the status line
  ## BEFORE the panes paint, so every cell of the screen has a surface and the
  ## terminal's own background is never what shows.
  for r in max(0, row) ..< min(g.height, row + height):
    for c in max(0, col) ..< min(g.width, col + width):
      g.cells[r * g.width + c].style.surface = surface

proc restyleRole*(g: var StyledGrid; row, col, width: int;
                  fromRole, toRole: SemanticRole) =
  ## Swap one role for another over `[col, col+width)` on `row` — how the
  ## focused pane's border roles are applied over a title row a pane painted.
  if row < 0 or row >= g.height:
    return
  for c in max(0, col) ..< min(g.width, col + width):
    let i = row * g.width + c
    if g.cells[i].style.role == fromRole:
      g.cells[i].style.role = toRole

proc restyle*(g: var StyledGrid; row, col, width: int;
              transform: proc(s: CellStyle): CellStyle) =
  ## Apply `transform` to every cell of `[col, col+width)` on `row`, leaving
  ## the runes alone.
  ##
  ## This is how the execution line's background highlight is painted: over
  ## cells whose foregrounds have already been decided by the gutter and the
  ## highlighter. Painting the background FIRST and the text over it would lose
  ## the background on every cell the text writes.
  if row < 0 or row >= g.height:
    return
  for c in max(0, col) ..< min(g.width, col + width):
    let i = row * g.width + c
    g.cells[i].style = transform(g.cells[i].style)

proc styleAt*(g: StyledGrid; row, col: int): CellStyle =
  ## The style of one cell. `DefaultCellStyle` outside the grid, so a test that
  ## reads past the edge gets an answer rather than a crash — every caller here
  ## asserts a coordinate it computed from the grid's own geometry.
  if row < 0 or row >= g.height or col < 0 or col >= g.width:
    return DefaultCellStyle
  g.cells[row * g.width + col].style

proc runeAt*(g: StyledGrid; row, col: int): string =
  if row < 0 or row >= g.height or col < 0 or col >= g.width:
    return " "
  g.cells[row * g.width + col].rune

proc rowText*(g: StyledGrid; row: int): string =
  ## The row as text — byte-identical to what CTUI-3's `Grid.rowText`
  ## produced for the same runes.
  result = ""
  if row < 0 or row >= g.height:
    return
  for c in 0 ..< g.width:
    result.add g.cells[row * g.width + c].rune

proc rowSpans*(g: StyledGrid; row: int): StyledRow =
  ## The row, run-length encoded by style.
  ##
  ## Adjacent cells sharing a style become one span, which matters for more
  ## than tidiness: each span is one `LayoutEntry` and one strip-cache key, so
  ## a row split into 80 single-cell spans would be 80 cache misses per frame
  ## and would put the single-step emission budget out of reach.
  result = @[]
  if row < 0 or row >= g.height or g.width <= 0:
    return
  var current = g.cells[row * g.width]
  var text = current.rune
  for c in 1 ..< g.width:
    let cell = g.cells[row * g.width + c]
    if cell.style == current.style:
      text.add cell.rune
    else:
      result.add StyledSpan(text: text, style: current.style)
      current = cell
      text = cell.rune
  result.add StyledSpan(text: text, style: current.style)

proc rowSpansIn*(g: StyledGrid; row, col, width: int): StyledRow =
  ## The `[col, col+width)` cells of `row`, run-length encoded by style.
  ##
  ## A pane owns a RECTANGLE of a shared screen, so a pane's own rows are a
  ## horizontal slice of the grid's. Written as its own walk rather than as a
  ## slice of `rowSpans`, because slicing an already-encoded row would have to
  ## cut a span in the middle and re-measure it in cells — the same arithmetic,
  ## done twice, with one more place to be wrong.
  result = @[]
  let lo = max(0, col)
  let hi = min(g.width, col + width)
  if row < 0 or row >= g.height or hi <= lo:
    return
  var current = g.styleAt(row, lo)
  var text = g.runeAt(row, lo)
  for c in lo + 1 ..< hi:
    let style = g.styleAt(row, c)
    if style == current:
      text.add g.runeAt(row, c)
    else:
      result.add StyledSpan(text: text, style: current)
      current = style
      text = g.runeAt(row, c)
  result.add StyledSpan(text: text, style: current)

func rowText*(row: StyledRow): string =
  ## The text of a already-encoded row.
  row.mapIt(it.text).join("")

proc cellCount*(row: StyledRow; ambiguous = awNarrow): int =
  ## How many terminal cells the row occupies.
  for span in row:
    for r in runes(span.text):
      result += cellsOfRune(r, ambiguous)

# ---------------------------------------------------------------------------
# Handing a row to the compositor
# ---------------------------------------------------------------------------

proc styledRowNode*(r: TerminalRenderer; row: StyledRow): TerminalNode =
  ## One screen row as a `div` of styled text children.
  ##
  ## See this module's header: the compositor emits one entry per child, at
  ## adjacent columns, IF AND ONLY IF at least one child carries a style. A row
  ## with none fuses into a single entry — the same thing CTUI-3's shell
  ## produced — which is why a screen with no styled pane on it emits
  ## byte-identical output to the pre-CTUI-5 shell.
  result = r.createElement("div")
  for span in row:
    if span.text.len == 0:
      continue
    let node = r.createTextNode(span.text)
    # A row that did not go through `degradeRows` still carries roles; see
    # this module's header for why the 16-colour Dark rung is the answer.
    let style = resolveRoles(span.style, cdAnsi16, dmDark)
    if style.fg.len > 0:
      r.setStyle(node, "color", style.fg)
    if style.bg.len > 0:
      r.setStyle(node, "background-color", style.bg)
    if style.underlineColor.len > 0:
      r.setStyle(node, "underline-color", style.underlineColor)
    for a in style.attrNames():
      r.setStyle(node, a, "true")
    r.appendChild(result, node)

proc styledRowsTree*(r: TerminalRenderer; rows: seq[StyledRow]): TerminalNode =
  ## A whole frame: one `div` per screen row.
  result = r.createElement("div")
  for row in rows:
    r.appendChild(result, styledRowNode(r, row))

# ---------------------------------------------------------------------------
# Small text helpers the pane modules share
# ---------------------------------------------------------------------------

proc cellWidthOf*(s: string; ambiguous: AmbiguousWidth): int =
  ## How many terminal cells `s` occupies — THE width function of the
  ## terminal front-end (Terminal-Adaptation §6.6), under an explicit
  ## ambiguous-width policy.
  ##
  ## A rune that takes no cell of its own — a combining mark, a zero-width
  ## joiner, a variation selector — counts NOTHING. It used to count one
  ## (`max(1, w)`), while the compositor, which draws no cell for it, counted
  ## none: a string with an accent or an emoji sequence was measured wider
  ## than it was drawn, and every cell after it on the row shifted.
  for r in runes(s):
    result += cellsOfRune(r, ambiguous)

proc cellWidthOf*(s: string): int =
  ## `cellWidthOf` on a narrow terminal — the spelling a caller that hands
  ## the width function on as a value (`measureLines`) uses.
  cellWidthOf(s, awNarrow)

proc padLeft*(s: string; width: int; ambiguous = awNarrow): string =
  ## `s` right-aligned in `width` CELLS (not bytes, not runes).
  let cells = cellWidthOf(s, ambiguous)
  if cells >= width:
    return s
  repeat(' ', width - cells) & s

proc pathBaseName*(path: string): string =
  ## The last component of a recorded path, splitting on BOTH separators.
  ##
  ## `std/os.extractFilename` is not used, for the reason
  ## `ct/trace/ctfs_sources.safePayloadPath` was fixed for in CTUI-4: a recorded
  ## path is whatever a recorder interned, a Windows recording carries
  ## backslashes, and a splitter that knows only its own host's separator shows
  ## the whole path as the "file name" on the other host. It also keeps
  ## `std/os` out of a view.
  ##
  ## LIVES HERE RATHER THAN IN `source_pane.nim`, where CTUI-5 put it: CTUI-6's
  ## `frame_item.nim` needs the same rule, and a second copy made every call
  ## site that imported both modules ambiguous.
  result = path
  for i in countdown(path.high, 0):
    if path[i] == '/' or path[i] == '\\':
      return path[i + 1 .. ^1]


proc cellSlice*(s: string; startCell, endCell: int;
                ambiguous = awNarrow): string =
  ## The `[startCell, endCell)` CELLS of `s`.
  ##
  ## By cell rather than by byte or by rune, because a syntax span is expressed
  ## in cells (see `app/syntax/highlighter.SyntaxSpan`) and a line may hold a
  ## wide glyph. A wide glyph straddling the boundary is included when its
  ## FIRST cell is inside, which keeps the slice's cell count right — dropping
  ## it would shift everything after it left by two columns.
  ##
  ## LIVES HERE RATHER THAN IN `source_pane.nim`, WHERE CTUI-5 PUT IT: CTUI-6's
  ## `frame_item.nim` needs the same cell arithmetic and must not import a pane
  ## to get it. `source_pane` re-exports this module, so every CTUI-5 call site
  ## resolves unchanged.
  result = ""
  var at = 0
  var lastIn = false
  for r in runes(s):
    let w = cellsOfRune(r, ambiguous)
    if w == 0:
      # Belongs to the rune before it: kept with it, never split from it.
      if lastIn:
        result.add $r
      continue
    if at >= endCell:
      break
    lastIn = at >= startCell
    if lastIn:
      result.add $r
    at += w

proc truncateToCells*(s: string; cells: int; ambiguous = awNarrow): string =
  ## `s` clipped to `cells` columns.
  if cells <= 0: "" else: cellSlice(s, 0, cells, ambiguous)

proc padRight*(s: string; width: int; ambiguous = awNarrow): string =
  ## `s` left-aligned in `width` CELLS (not bytes, not runes), and clipped to
  ## them.
  ##
  ## By cell for `padLeft`'s reason: a recorded path may hold a wide glyph, and
  ## a field padded by BYTES would shift every column after it. Clipping is part
  ## of the contract — a field is a COLUMN a Tier-2 case reads at a fixed
  ## offset, so an over-long value must lose its tail rather than the layout.
  let cells = cellWidthOf(s, ambiguous)
  if cells >= width: truncateToCells(s, width, ambiguous)
  else: s & repeat(' ', width - cells)

proc repeatGlyph*(glyph: string; cells: int; ambiguous = awNarrow): string =
  ## `glyph` repeated until it occupies `cells` columns.
  ##
  ## EVERY PANE TITLE ENDS WITH ONE OF THESE, and this exists because the
  ## obvious spelling is QUADRATIC:
  ##
  ##     while cellWidthOf(rule) < want: rule.add glyph
  ##
  ## `cellWidthOf` walks the whole string and allocates per rune, so filling
  ## `n` cells costs O(n^2) rune iterations. Measured on 2026-09-06 while taking
  ## CTUI-8's seek-latency figure, at width 200, best of 60, load 0.7:
  ## `timeline_bar.titleRowSpans` took **8.008 ms** of an 8.479 ms repaint, and
  ## the rule loop was all of it. With this proc it is **0.032 ms**, and the
  ## whole `timelineBarScreen` falls from **8.479 ms to 0.484 ms**.
  ##
  ## The same loop was in EVERY pane title this front-end draws, and all of them
  ## are replaced. Measured the same way, at width 200, best of 60:
  ##
  ##     views/timeline_bar.titleRowSpans    8.008 ms -> 0.034 ms
  ##     views/variables.titleRowSpans       9.950 ms -> 0.012 ms
  ##     views/call_stack.titleRowSpans      8.710 ms -> 0.026 ms
  ##     views/source_pane.titleRowSpans     9.262 ms -> 0.021 ms
  ##     views/shell.titleRow / .tabRow      8.011 ms -> 0.006 ms
  ##
  ## `shell.titleRow` and `shell.tabRow` spelled it with `header.textCells`
  ## rather than `cellWidthOf`, which is why a grep for the `cellWidthOf` form
  ## missed them; they are the HOTTEST of the five, because they draw every pane
  ## that has no painter of its own plus every tab strip, on every repaint.
  ##
  ## The cost is quadratic in the pane's WIDTH, so a 46- or 60-cell pane pays a
  ## tenth of what a 200-cell one does — but it is the same defect, and "milder"
  ## is not a reason to leave one behind.
  ##
  ## The glyph's own width is measured ONCE. `─`, `━` and `═` are all one cell,
  ## but a caller is free to pass something wider and the answer must still not
  ## overrun the field.
  result = ""
  if cells <= 0 or glyph.len == 0:
    return
  let unit = max(1, cellWidthOf(glyph, ambiguous))
  var at = 0
  while at + unit <= cells:
    result.add glyph
    at += unit

proc paintGlyph*(g: var StyledGrid; row, col: int; role: GlyphRole;
                 style = DefaultCellStyle) =
  ## Paint the glyph `role` resolves to on this frame's profile. A
  ## reverse-video space (`RvSpace`) is a space with `reverse` set.
  let glyph = g.glyphs.glyph(role)
  if glyph == RvSpace:
    var s = style
    s.reverse = true
    g.paint(row, col, " ", s)
  else:
    g.paint(row, col, glyph, style)

proc glyphText*(g: StyledGrid; role: GlyphRole): string =
  ## The glyph as TEXT, for a view that builds a string: a reverse-video
  ## space reads as a space here (only `paintGlyph` can reverse it).
  let glyph = g.glyphs.glyph(role)
  if glyph == RvSpace: " " else: glyph
