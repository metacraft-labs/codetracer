## test_tab_strip_scroll_clicks.nim — a click on a SCROLLED tab strip
## activates the tab drawn under the pointer.
##
## ## The defect
##
## A stack whose labels are wider than its strip SCROLLS: `views/shell`
## paints a window of the labels that keeps the active tab whole, with `‹` on
## the strip's first cell when tabs before the window are hidden and `›` on
## its last when a label after it is cut or hidden. The binding's
## click-to-tab mapping — `binding.tabAtCell` for a built-in region's strip,
## `binding.stackTabAt` for a strip holding an extension's pane — read the
## UNSCROLLED span table instead. So once a strip had scrolled by N tabs, a
## click on the k-th tab shown activated the tab that sat at that column
## before the scroll (tab k, or one hidden behind `‹`), not tab N + k; and a
## click on `‹` or `›` activated a hidden tab.
##
## ## The oracle is the painted row
##
## Every column clicked here is read off the strip `shellScreen` painted, by
## finding each tab's label text on it, and every expectation is the tab
## whose label is drawn there. Nothing below calls `tab_strip`'s scroll
## arithmetic: the property is "a click lands on the tab DRAWN under it",
## whatever rule the painter scrolls by. What the file does state by hand is
## WHERE each arrangement's window starts (`consecutiveFrom`), worked out
## from §3.1's label rule in each case's comment, so a strip that stopped
## scrolling — or scrolled to a different tab — fails as that, rather than
## leaving every click "correct" over a window nobody checked.
##
## Each click starts from a fresh binding on the same arrangement, because
## activating a tab can move the window; and each label is clicked on its
## first cell, its middle and its last — the strip's two EDGES are the first
## cell after `‹` and the last cell before `›` (or the strip's end). The
## marks themselves are on no tab: a click on one changes nothing.
##
## The strip of a region with a pane to its right is one cell narrower than
## its rectangle (the divider), and the last case reads it there: a mapping
## at the rectangle's width would put `›` on the divider.
##
## ## Tier
##
## Tier 1 (`docs/tui-testing.md`): a layout gesture asserted on the resulting
## `Layout`, through the real binding, projection and shell painter. No
## mocks: the arrangement is a real layout value, the frame is the shipped
## painter's.

import std/[algorithm, strutils, unittest]
from std/unicode import Rune, runes, `$`
import ../../../../common/assertion_tally

import ct_docking_layout/layout_model
import headless_app/codetracer_panes

import ../input/mouse
import ../layout/binding
import ../layout/cells
import ../layout/profile
import ../layout/project
import ../views/shell

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads exactly this
# spelling as a RUNTIME assertion count.
const ExpectedAssertions = 49

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  Cols = 120
  Rows = 40
    ## `row([editor 2, stack 1])` at 120 columns: the editor 80, the stack the
    ## 40 on the right — flush with the body, so its strip is all 40 cells
    ## (no divider column). The labels below need far more than that.

  BesideCols = 141
    ## `row([editor 80, stack 41, call trace 20])` at 141 columns: the stack's
    ## rectangle is 41 cells and its last is the divider before the Call
    ## Trace, so its strip is again 40 cells — but not its rectangle's width.

  LeftMarkGlyph = "‹"
  RightMarkGlyph = "›"
    ## The overflow marks the unicode glyph tier draws (`grOverflowLeft`,
    ## `grOverflowRight`), which is the tier `shellScreen` paints at.

  MetricsPane = "acme-tools.metrics/overview"
  FlamePane = "acme-tools.flame/flame"
  HeapPane = "acme-tools.heap/profile"
  LogsPane = "acme-tools.logs/tail"

  BuiltinStack = [paneState, paneScratchpad, panePointList, paneEventLog,
                  paneTerminalOutput, paneProblems, paneRequests,
                  paneTestResults]
    ## Labels (title + 2) 11, 12, 8, 11, 17, 10, 10 and 7 cells, one-cell
    ## gaps: tab i starts at 0, 12, 25, 34, 46, 64, 75, 86 and the strip needs
    ## 93 cells. Titles are the terminal's own names (`terminalPaneName`).

type
  Shown = object
    ## A tab's label as the painter drew it on the strip.
    tab: int
      ## The stack child it names.
    first, last: int
      ## The absolute columns of its first and last DRAWN cell.
    cut: bool
      ## Drawn only in part, against `›`.

  StripShot = object
    ## The strip as painted, read off the frame.
    area: CellArea
    cells: seq[string]
      ## One string per cell, over the region's width.
    leftMark, rightMark: bool
    shown: seq[Shown]
      ## Left to right.

  ClickReport = object
    ## What clicking every cell of interest on a strip did.
    shot: StripShot
    clicks: int
    markClicks: int
    mismatches: seq[string]

proc builtinTitles(): seq[string] =
  for p in BuiltinStack:
    result.add terminalPaneName(p)

proc builtinArrangement(active: int): Layout =
  ## Source beside a stack of eight built-in panes, tab `active` shown.
  var tabs: seq[LayoutNode] = @[]
  for p in BuiltinStack:
    tabs.add pane(p)
  initLayout(row([pane(paneEditor, weight = 2.0),
                  stack(tabs, activeIndex = active, weight = 1.0)]))

const MixedTitles = ["Variables", "Metrics", "Scratchpad", "Flame", "Points",
                     "Heap Profile", "Problems", "Logs"]
  ## Labels 11, 9, 12, 7, 8, 14, 10 and 6 cells: tab i starts at 0, 12, 22,
  ## 35, 43, 52, 67 and 78, and the strip needs 84 cells.

proc mixedStack(active: int; weight: float): LayoutNode =
  ## A stack that alternates built-in panes and an extension's: its strip is
  ## a BUILT-IN region's while a built-in tab is shown and a CONTRIBUTED
  ## region's while an extension's is (`projection.contributed`), so the
  ## lookups through `binding.stackTabAt` are both on it.
  stack([pane(paneState), contributedPaneNode(MetricsPane, "Metrics"),
         pane(paneScratchpad), contributedPaneNode(FlamePane, "Flame"),
         pane(panePointList), contributedPaneNode(HeapPane, "Heap Profile"),
         pane(paneProblems), contributedPaneNode(LogsPane, "Logs")],
        activeIndex = active, weight = weight)

proc mixedArrangement(active: int): Layout =
  ## Source beside the mixed stack, the stack flush with the body's edge.
  initLayout(row([pane(paneEditor, weight = 2.0), mixedStack(active, 1.0)]))

proc mixedBesideArrangement(active: int): Layout =
  ## The mixed stack between Source and the Call Trace: its rectangle ends in
  ## the divider column (`BesideCols`).
  initLayout(row([pane(paneEditor, weight = 80.0), mixedStack(active, 41.0),
                  pane(paneCalltrace, weight = 20.0)]))

proc theStack(l: Layout): LayoutNode =
  ## The arrangement's one stack: the root row's second child.
  if l.tree.isNil or l.tree.children.len < 2: nil else: l.tree.children[1]

proc activeOf(b: LayoutBinding): int =
  ## The index of the tab the stack shows, or -1 when there is no stack.
  let s = theStack(b.layout)
  if s.isNil or s.kind != lnStack: -1 else: s.activeIndex

proc stripAreaIn(p: Projection; tabCount: int): CellArea =
  ## The rectangle of the region showing the stack, from either namespace.
  for r in p.regions:
    if r.activeTab >= 0 and r.tabs.len == tabCount:
      return r.area
  for r in p.contributed:
    if r.activeTab >= 0 and r.tabs.len == tabCount:
      return r.area
  CellArea()

proc paintedFrame(l: Layout; cols: int): ShellScreen =
  ## The frame the shell paints for `l` — the screen a user clicks on.
  var model = newShellModel(cols, Rows)
  model.layout = l.tree
  model.docked = l.docked
  shellScreen(model, cols, Rows)

proc stripShot(screen: ShellScreen; area: CellArea; stripCells: int;
               titles: openArray[string]): StripShot =
  ## The strip of the region at `area`, `stripCells` wide, as painted: its
  ## cells, its marks and every label found on it by its text.
  result.area = area
  var row: seq[string] = @[]
  for r in runes(screen.rows[area.row]):
    row.add $r
  for c in area.col ..< min(row.len, area.col + stripCells):
    result.cells.add row[c]
  # One character per cell — a non-ASCII glyph (a mark) as '#' — so a label
  # is found by its text and its offset IS its cell. The titles are ASCII.
  var flat = ""
  for c in result.cells:
    flat.add(if c.len == 1: c[0] else: '#')
  result.leftMark = result.cells.len > 0 and result.cells[0] == LeftMarkGlyph
  result.rightMark = result.cells.len > 0 and result.cells[^1] == RightMarkGlyph
  for i, t in titles:
    let at = flat.find(" " & t & " ")
    if at >= 0:
      result.shown.add Shown(tab: i, first: area.col + at,
                             last: area.col + at + t.len + 1)
  result.shown.sort(proc (a, b: Shown): int = cmp(a.first, b.first))
  # A label CUT by `›`: the cells from one past the last whole label's gap
  # up to the mark spell the start of the next tab's label (§3.1: one space
  # between labels, each padded by one space).
  if result.rightMark and result.shown.len > 0:
    let next = result.shown[^1].tab + 1
    let start = result.shown[^1].last - area.col + 2
    let markAt = result.cells.len - 1
    if next < titles.len and start < markAt:
      let drawn = flat[start ..< markAt]
      if drawn.strip.len > 0 and (" " & titles[next] & " ").startsWith(drawn):
        result.shown.add Shown(tab: next, first: area.col + start,
                               last: area.col + markAt - 1, cut: true)

proc clickCell(b: LayoutBinding; geom: LayoutGeometry; row, col: int) =
  ## A press and a release on one cell: a click (`binding.onMouse`).
  discard b.onMouse(geom, MouseEvent(kind: mekPress, button: mbLeft,
                                     row: row, col: col))
  discard b.onMouse(geom, MouseEvent(kind: mekRelease, button: mbLeft,
                                     row: row, col: col))

proc clickEveryShownTab(arrangement: proc (active: int): Layout;
                        titles: openArray[string]; active: int;
                        cols = Cols): ClickReport =
  ## Paint `arrangement(active)` at `cols` columns, read its strip, then click
  ## the first, the middle and the last drawn cell of every label shown —
  ## each from a fresh binding — and the `‹` / `›` cells. Returns every click
  ## whose result was not the tab drawn under it (for a mark: any tab change
  ## at all).
  let l = arrangement(active)
  let screen = paintedFrame(l, cols)
  let probe = newLayoutBinding(arrangement(active), lpStandard)
  let area = stripAreaIn(probe.geometry(bodyArea(cols, Rows)).projection,
                         titles.len)
  # PLAT-47's divider rule, restated rather than read from `paneFrame`: a
  # region with a pane to its right gives its last column to the divider,
  # and its strip ends one cell short of its rectangle.
  let stripCells = if area.col + area.width < cols: area.width - 1
                   else: area.width
  result.shot = stripShot(screen, area, stripCells, titles)
  # THE FRAME AND THE HIT-TEST READ ONE ARRANGEMENT: the strip the shell
  # painted is at the rectangle the binding's geometry names.
  if area.width <= 0 or stripAreaIn(screen.projection, titles.len) != area:
    result.mismatches.add "the binding's strip " & $area &
      " is not the painted one"
    return
  for s in result.shot.shown:
    for col in [s.first, (s.first + s.last) div 2, s.last]:
      let b = newLayoutBinding(arrangement(active), lpStandard)
      let geom = b.geometry(bodyArea(cols, Rows))
      b.clickCell(geom, area.row, col)
      inc result.clicks
      if b.activeOf() != s.tab:
        result.mismatches.add "column " & $col & " is drawn as '" &
          titles[s.tab] & "' (tab " & $s.tab & ") but the click showed tab " &
          $b.activeOf()
  var marks: seq[int] = @[]
  if result.shot.leftMark: marks.add area.col
  if result.shot.rightMark: marks.add area.col + stripCells - 1
  for col in marks:
    let b = newLayoutBinding(arrangement(active), lpStandard)
    let geom = b.geometry(bodyArea(cols, Rows))
    b.clickCell(geom, area.row, col)
    inc result.markClicks
    if b.activeOf() != active:
      result.mismatches.add "the mark at column " & $col &
        " is on no tab, but the click showed tab " & $b.activeOf() &
        " (was " & $active & ")"

proc consecutiveFrom(shot: StripShot; first: int): bool =
  ## The labels shown are tabs `first`, `first + 1`, … with none missing.
  for k, s in shot.shown:
    if s.tab != first + k:
      return false
  shot.shown.len > 0

template explain(r: ClickReport) =
  checkpoint("strip: '" & r.shot.cells.join("") & "' at " & $r.shot.area)
  for s in r.shot.shown:
    checkpoint("  tab " & $s.tab & " drawn at " & $s.first & ".." & $s.last &
               (if s.cut: " (cut)" else: ""))
  # All of them: at most three per label shown and one per mark.
  for m in r.mismatches:
    checkpoint(m)

suite "a click on a scrolled tab strip activates the tab drawn under it":

  test "scrolled to its last tab: ‹ Problems Requests Tests":
    # Tab 7 (Tests, 86..92) is shown: the window keeps it whole within the 38
    # cells between the marks, so it starts at the first tab at or after
    # column 93 - 38 = 55 — Problems (64), tab 5. Scrolled by N = 5; nothing
    # after Tests, so no `›`.
    let r = clickEveryShownTab(builtinArrangement, builtinTitles(), 7)
    explain(r)
    ck r.shot.leftMark
    ck not r.shot.rightMark
    ck r.shot.consecutiveFrom(5)
    ck r.shot.shown.len == 3
    ck r.clicks == 3 * 3
    ck r.markClicks == 1
    ck r.mismatches.len == 0

  test "scrolled part-way: ‹ Points Event Log Terminal Output ›":
    # Tab 4 (Terminal Output, 46..62) is shown: 63 - 38 = 25, Points, tab 2.
    # From there Terminal Output ends on the strip's 39th cell and Problems
    # would start on its 41st, so `›` takes the last cell and nothing is cut.
    let r = clickEveryShownTab(builtinArrangement, builtinTitles(), 4)
    explain(r)
    ck r.shot.leftMark
    ck r.shot.rightMark
    ck r.shot.consecutiveFrom(2)
    ck r.shot.shown.len == 3
    ck r.shot.shown.len > 0 and not r.shot.shown[^1].cut
    ck r.clicks == 3 * 3
    ck r.markClicks == 2
    ck r.mismatches.len == 0

  test "scrolled by one tab, the narrowest scroll there is":
    # Tab 2 (Points, 25..32) is shown: 33 - 38 < 0 would fit from tab 0, so
    # the window starts at 0 and nothing is hidden on the left — no `‹`. The
    # LEFT edge of a strip that did not scroll is tab 0's first cell.
    let r = clickEveryShownTab(builtinArrangement, builtinTitles(), 2)
    explain(r)
    ck not r.shot.leftMark
    ck r.shot.rightMark
    ck r.shot.consecutiveFrom(0)
    ck r.mismatches.len == 0
    # Tab 3 (Event Log, 34..44): 45 - 38 = 7, so the window starts at
    # Scratchpad (12), tab 1 — scrolled by exactly one tab.
    let one = clickEveryShownTab(builtinArrangement, builtinTitles(), 3)
    explain(one)
    ck one.shot.leftMark
    ck one.shot.rightMark
    ck one.shot.consecutiveFrom(1)
    ck one.clicks == 3 * one.shot.shown.len
    ck one.markClicks == 2
    ck one.mismatches.len == 0

  test "an extension's tab and a built-in one on a scrolled built-in strip":
    # Tab 6 (Problems, 67..76) is shown — a BUILT-IN region: 77 - 38 = 39,
    # Points (43), tab 4. Heap Profile (an extension's, through
    # `contributedTabAtCell`) and Problems follow, and Logs is CUT by `›`:
    # its label starts on the strip's 37th cell.
    let r = clickEveryShownTab(mixedArrangement, MixedTitles, 6)
    explain(r)
    ck r.shot.leftMark
    ck r.shot.rightMark
    ck r.shot.consecutiveFrom(4)
    ck r.shot.shown.len == 4
    ck r.shot.shown.len > 0 and r.shot.shown[^1].cut
    ck r.clicks == 4 * 3
    ck r.markClicks == 2
    ck r.mismatches.len == 0

  test "a built-in tab and an extension's on a scrolled extension's strip":
    # Tab 7 (Logs, 78..83) is shown — a CONTRIBUTED region: 84 - 38 = 46,
    # Heap Profile (52), tab 5. Problems is a built-in tab on an extension's
    # strip (`builtinTabInContributedAt`); Logs ends the strip, so no `›`.
    let r = clickEveryShownTab(mixedArrangement, MixedTitles, 7)
    explain(r)
    ck r.shot.leftMark
    ck not r.shot.rightMark
    ck r.shot.consecutiveFrom(5)
    ck r.shot.shown.len == 3
    ck r.clicks == 3 * 3
    ck r.markClicks == 1
    ck r.mismatches.len == 0

  test "beside another pane, the strip is read at its painted width":
    # The mixed stack with tab 6 shown, as above, but with the Call Trace to
    # its right: its rectangle is 41 cells and the last is the divider, so
    # the strip the shell paints is 40 — the same window, `›` on the 40th
    # cell. Read at the rectangle's 41 the hit-test would put `›` on the
    # divider and Logs under the `›` drawn on the 40th.
    let r = clickEveryShownTab(mixedBesideArrangement, MixedTitles, 6,
                               BesideCols)
    explain(r)
    ck r.shot.area.width == 41
    ck r.shot.leftMark
    ck r.shot.rightMark
    ck r.shot.consecutiveFrom(4)
    ck r.shot.shown.len == 4
    ck r.shot.shown.len > 0 and r.shot.shown[^1].cut
    ck r.clicks == 4 * 3
    ck r.markClicks == 2
    ck r.mismatches.len == 0

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
