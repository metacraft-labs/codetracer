## test_layout_zoom_terminal.nim — the terminal's zoom is the docking core's.
##
## Layout-Gestures §6 and §7.2: the terminal keeps no zoom state of its own.
## `layout.zoom` sets the core's `Layout.zoom` (with a layout binding) or the
## runtime's `LayoutZoom` (without one), and the frame draws the REGION
## holding the zoomed pane — its stack with the tab strip — so switching tabs
## inside a zoomed stack keeps the zoom. Real runtime, real frames: every
## check reads the screen the runtime paints or the binding's committed
## layout.
##
## A zoomed strip too narrow for its labels SCROLLS like any other
## (`tab_strip.tabStripView`), and a press on it is read by the runtime's own
## zoomed-strip hit-test (`runtime.routeMouseReport`), not the binding's: the
## last suite below clicks such a strip cell by cell, read off the frame.

import std/[algorithm, json, options, sequtils, strutils, unicode, unittest]
import ../../../common/assertion_tally

import ../app/runtime
import ../app/views/shell
import ../app/layout/binding
import ../app/layout/cells
import ../app/layout/project
import ../app/theme/capabilities
import ct_docking_layout/[layout_interaction, layout_model]
import headless_app/codetracer_panes

const ExpectedAssertions = 46

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  Cols = 200
  Rows = 70

proc caps(): TerminalCapabilities =
  resolveCapabilities(
    initTerminalEnv(term = "xterm-256color", colorterm = "truecolor",
                    lang = "en_US.UTF-8"),
    initCapabilityFlags())

proc newRuntime(bound = true): TuiRuntime =
  result = newTuiRuntime(newTuiApp(), caps(), Cols, Rows)
  if bound:
    discard result.enableLayoutBinding()
  result.refreshMenuForKeymap()

proc sgr(code, row, col: int; release = false): string =
  "\x1b[<" & $code & ";" & $(col + 1) & ";" & $(row + 1) &
    (if release: "m" else: "M")

proc firstStack(node: LayoutNode): LayoutNode =
  ## The first stack of `node` holding two or more built-in panes.
  if node.isNil: return nil
  if node.kind == lnStack and node.children.len >= 2:
    var builtins = 0
    for c in node.children:
      if c.kind == lnPane and c.id.isBuiltin: inc builtins
    if builtins >= 2: return node
  for c in node.children:
    let s = firstStack(c)
    if not s.isNil: return s
  nil

proc tabNames(stack: LayoutNode): seq[string] =
  for c in stack.children:
    if c.kind == lnPane and c.id.isBuiltin:
      result.add terminalPaneName(paneKind(c.id).get)

proc screenText(rt: TuiRuntime): string =
  rt.shellScreenOf().rows.join("\n")

suite "Layout-Gestures §6: the terminal's zoom is the core's":

  test "zoom draws the stack with its strip; the tree and the undo log do not move":
    let rt = newRuntime()
    let b = rt.app.layoutBinding
    let stack = firstStack(b.layout.tree)
    doAssert not stack.isNil, "the shared default has a stack of two panes"
    let active = paneKind(stack.children[stack.activeIndex].id).get
    ck rt.focus.focusPaneKind(active)
    let treeBefore = $b.layout.tree
    let screenBefore = rt.screenText()
    discard rt.toggleLayoutZoom(active, zmRegion)
    ck b.layout.zoom.mode == zmRegion
    ck rt.shownZoom.zoomedPane == active
    # The zoomed region is one region filling the body…
    let g = rt.paintedGeometry()
    ck g.projection.regions.len == 1
    ck g.projection.regions[0].area.width == g.inner.width
    # …and it is the STACK: every tab of it is on the strip.
    let shown = rt.screenText()
    ck tabNames(stack).allIt(shown.contains(it))
    # Projection state only: the tree is byte-identical, nothing to undo.
    ck $b.layout.tree == treeBefore
    ck b.undoLayout().status == lasNoOp
    # Leaving is exact.
    discard rt.toggleLayoutZoom(active, zmRegion)
    ck b.layout.zoom.mode == zmOff
    ck rt.screenText() == screenBefore

  test "switching tabs inside the zoomed stack keeps the zoom":
    let rt = newRuntime()
    let b = rt.app.layoutBinding
    let stack = firstStack(b.layout.tree)
    let active = paneKind(stack.children[stack.activeIndex].id).get
    let other = paneKind(
      stack.children[(stack.activeIndex + 1) mod stack.children.len].id).get
    discard rt.focus.focusPaneKind(active)
    discard rt.toggleLayoutZoom(active, zmRegion)
    ck b.dispatch(cmdActivateTab(toPaneId(other))).status == lasApplied
    ck b.layout.zoom.mode == zmRegion
    ck rt.paintedGeometry().projection.regions[0].pane == other
    # …and by mouse: a press on the strip's other tab shows it, zoomed.
    let strip = rt.paintedGeometry().projection.regions[0].area.row
    let line = rt.shellScreenOf().rows[strip]
    let i = line.find(terminalPaneName(active))
    ck i >= 0
    let at = (strip, line[0 ..< max(i, 0)].runeLen + 1)
    discard rt.handleToken(sgr(0, at[0], at[1]), 0)
    discard rt.handleToken(sgr(0, at[0], at[1], release = true), 0)
    ck rt.paintedGeometry().projection.regions[0].pane == active
    ck b.layout.zoom.mode == zmRegion

  test "a drag from the zoomed strip's tab leaves the zoom and drags the tab":
    let rt = newRuntime()
    let b = rt.app.layoutBinding
    let stack = firstStack(b.layout.tree)
    let active = paneKind(stack.children[stack.activeIndex].id).get
    discard rt.focus.focusPaneKind(active)
    discard rt.toggleLayoutZoom(active, zmRegion)
    let strip = rt.paintedGeometry().projection.regions[0].area.row
    let line = rt.shellScreenOf().rows[strip]
    let i = line.find(terminalPaneName(active))
    ck i >= 0
    let col = line[0 ..< max(i, 0)].runeLen + 1
    discard rt.handleToken(sgr(0, strip, col), 0)
    discard rt.handleToken(sgr(32, strip + 10, col + 20), 0)
    ck b.layout.zoom.mode == zmOff
    ck b.interaction.kind == ikDraggingTab

  test "zoom follows focus; directional focus reads the unzoomed tree":
    let rt = newRuntime()
    ck rt.focus.focusPaneKind(paneEditor)
    discard rt.toggleLayoutZoom(paneEditor, zmRegion)
    ck rt.shownZoom.zoomedPane == paneEditor
    ck rt.focus.focusPaneKind(paneState)
    ck rt.shownZoom.zoomedPane == paneState
    ck rt.paintedGeometry().projection.regions[0].pane == paneState

  test "zoom-window hides the dock strips; zoom-region keeps them":
    let rt = newRuntime()
    let b = rt.app.layoutBinding
    ck b.dispatch(cmdDock(toPaneId(paneEventLog), leLeft)).status == lasApplied
    discard rt.focus.focusPaneKind(paneEditor)
    discard rt.toggleLayoutZoom(paneEditor, zmRegion)
    ck rt.paintedGeometry().strips.len > 0
    discard rt.toggleLayoutZoom(paneEditor, zmWindow)
    ck b.layout.zoom.mode == zmWindow
    ck rt.paintedGeometry().strips.len == 0

  test "without a binding the runtime holds the same core value":
    let rt = newRuntime(bound = false)
    ck rt.focus.focusPaneKind(paneEditor)
    discard rt.toggleLayoutZoom(paneEditor, zmRegion)
    ck rt.zoom.mode == zmRegion and rt.zoom.pane == toPaneId(paneEditor)

const
  NarrowCols = 60
  NarrowRows = 30
    ## A terminal narrow enough that `WideStack`, zoomed, scrolls: its labels
    ## need 93 cells and the zoomed region is the whole 60-cell body.

  WideStack = [paneState, paneScratchpad, panePointList, paneEventLog,
               paneTerminalOutput, paneProblems, paneRequests,
               paneTestResults]
    ## Labels (title + 2) 11, 12, 8, 11, 17, 10, 10 and 7 cells, one-cell
    ## gaps: tab i starts at 0, 12, 25, 34, 46, 64, 75, 86 and the strip
    ## needs 93 cells. Titles are the terminal's names (`terminalPaneName`).

type
  ZoomedLabel = object
    ## A tab's label as the frame shows it on the zoomed strip.
    tab: int
    first, last: int
      ## The absolute columns of its first and last DRAWN cell.

  ZoomedClicks = object
    ## What clicking every label cell and mark of a zoomed strip did.
    row, col, width: int
      ## The strip: its row, its first column and its width in cells.
    cells: seq[string]
    leftMark, rightMark: bool
    labels: seq[ZoomedLabel]
      ## Left to right; the last one may be cut by `›`.
    clicks, markClicks: int
    mismatches: seq[string]

proc wideStackTitles(): seq[string] =
  for p in WideStack:
    result.add terminalPaneName(p)

proc zoomedWideStack(active: int): TuiRuntime =
  ## A `NarrowCols` runtime arranged as Source beside `WideStack`, tab
  ## `active` shown and zoomed (`layout.zoom`). The arrangement is ADOPTED as
  ## a saved document (`adoptLayoutDocument`), the session's own way in, so
  ## the focus ring and the binding agree about it.
  result = newTuiRuntime(newTuiApp(), caps(), NarrowCols, NarrowRows)
  discard result.enableLayoutBinding()
  result.refreshMenuForKeymap()
  var tabs: seq[LayoutNode] = @[]
  for p in WideStack:
    tabs.add pane(p)
  let arrangement = initLayout(row([pane(paneEditor, weight = 2.0),
                                    stack(tabs, activeIndex = active,
                                          weight = 1.0)]))
  let report = result.adoptLayoutDocument("/nowhere/zoomed-strip.json",
                                          $saveLayout(arrangement))
  doAssert report.status == lrsRestored, $report
  discard result.focus.focusPaneKind(WideStack[active])
  discard result.toggleLayoutZoom(WideStack[active], zmRegion)
  doAssert result.shownZoom.zoomedPane == WideStack[active]

proc zoomedShows(rt: TuiRuntime): int =
  ## The index in `WideStack` of the pane the zoomed region shows, or -1.
  let regions = rt.paintedGeometry().projection.regions
  if regions.len != 1: return -1
  WideStack.find(regions[0].pane)

proc clickZoomedStrip(active: int): ZoomedClicks =
  ## Zoom `WideStack` on tab `active`, read its strip off the frame, then
  ## click the first, the middle and the last drawn cell of every label —
  ## each in a fresh runtime, since a click moves the window — and the `‹` /
  ## `›` cells, which must change nothing.
  let titles = wideStackTitles()
  let rt = zoomedWideStack(active)
  let regions = rt.paintedGeometry().projection.regions
  if regions.len != 1:
    result.mismatches.add "the zoom painted " & $regions.len & " regions"
    return
  # The zoomed region is the body's whole width, so no divider: its strip is
  # its rectangle's width.
  let area = regions[0].area
  result.row = area.row
  result.col = area.col
  result.width = area.width
  var line: seq[string] = @[]
  for r in runes(rt.shellScreenOf().rows[area.row]):
    line.add $r
  for c in area.col ..< min(line.len, area.col + area.width):
    result.cells.add line[c]
  # One character per cell (a mark as '#'), so a label's offset IS its cell.
  var flat = ""
  for c in result.cells:
    flat.add(if c.len == 1: c[0] else: '#')
  result.leftMark = result.cells.len > 0 and result.cells[0] == "‹"
  result.rightMark = result.cells.len > 0 and result.cells[^1] == "›"
  for i, t in titles:
    let at = flat.find(" " & t & " ")
    if at >= 0:
      result.labels.add ZoomedLabel(tab: i, first: area.col + at,
                                    last: area.col + at + t.len + 1)
  result.labels.sort(proc (a, b: ZoomedLabel): int = cmp(a.first, b.first))
  # A label cut by `›` starts one gap after the last whole one.
  if result.rightMark and result.labels.len > 0:
    let next = result.labels[^1].tab + 1
    let start = result.labels[^1].last - area.col + 2
    let markAt = result.cells.len - 1
    if next < titles.len and start < markAt and
       (" " & titles[next] & " ").startsWith(flat[start ..< markAt]):
      result.labels.add ZoomedLabel(tab: next, first: area.col + start,
                                    last: area.col + markAt - 1)
  for label in result.labels:
    for col in [label.first, (label.first + label.last) div 2, label.last]:
      let fresh = zoomedWideStack(active)
      discard fresh.handleToken(sgr(0, area.row, col), 0)
      discard fresh.handleToken(sgr(0, area.row, col, release = true), 0)
      inc result.clicks
      if fresh.zoomedShows() != label.tab or not fresh.shownZoom.active:
        result.mismatches.add "column " & $col & " is drawn as '" &
          titles[label.tab] & "' (tab " & $label.tab & ") but the zoom shows " &
          $fresh.zoomedShows()
  var marks: seq[int] = @[]
  if result.leftMark: marks.add area.col
  if result.rightMark: marks.add area.col + area.width - 1
  for col in marks:
    let fresh = zoomedWideStack(active)
    discard fresh.handleToken(sgr(0, area.row, col), 0)
    discard fresh.handleToken(sgr(0, area.row, col, release = true), 0)
    inc result.markClicks
    if fresh.zoomedShows() != active:
      result.mismatches.add "the mark at column " & $col &
        " is on no tab, but the zoom shows " & $fresh.zoomedShows() &
        " (was " & $active & ")"

proc fromTab(r: ZoomedClicks; first: int): bool =
  ## The labels shown are tabs `first`, `first + 1`, … with none missing.
  for k, label in r.labels:
    if label.tab != first + k:
      return false
  r.labels.len > 0

template explainZoomed(r: ZoomedClicks) =
  checkpoint("zoomed strip: '" & r.cells.join("") & "' at row " & $r.row &
             ", columns " & $r.col & ".." & $(r.col + r.width - 1))
  for label in r.labels:
    checkpoint("  tab " & $label.tab & " drawn at " & $label.first & ".." &
               $label.last)
  for m in r.mismatches:
    checkpoint(m)

suite "Layout-Gestures §6.2: a click on a zoomed strip that scrolled":

  test "scrolled to its last tab: the left edge after ‹":
    # Tests (86..92) shown on the 60-cell strip: the window keeps it whole in
    # the 58 cells between the marks, so it starts at the first tab at or
    # after 93 - 58 = 35 — Terminal Output (46), tab 4. Nothing after Tests,
    # so no `›`.
    let r = clickZoomedStrip(7)
    explainZoomed(r)
    ck r.width == NarrowCols
    ck r.leftMark
    ck not r.rightMark
    ck r.fromTab(4)
    ck r.labels.len == 4
    ck r.clicks == 4 * 3
    ck r.markClicks == 1
    ck r.mismatches.len == 0

  test "scrolled part-way: both marks, the right edge cut by ›":
    # Terminal Output (46..62) shown: 63 - 58 = 5, so the window starts at
    # Scratchpad (12), tab 1. Problems starts on the strip's 54th cell and is
    # cut by `›` on its 60th.
    let r = clickZoomedStrip(4)
    explainZoomed(r)
    ck r.width == NarrowCols
    ck r.leftMark
    ck r.rightMark
    ck r.fromTab(1)
    ck r.labels.len == 5
    ck r.clicks == 5 * 3
    ck r.markClicks == 2
    ck r.mismatches.len == 0

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
