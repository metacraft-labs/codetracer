## test_sessions_bar_fit_agrees_across_hosts.nim — **the sessions bar puts
## the same tabs in the same places in the web, GPUI and the terminal.**
##
## Each host fits the bar's tabs with the one shared fit
## (`common/view_vocabulary/sessions_bar_fit.fitSessionsBar`), but each builds
## the fit's input itself: the room its line and a row leave, and the width
## it counts each tab at. Two hosts that counted the active tab differently,
## or gave the line a different room, would draw a different number of tabs
## behind `+N` for the same window, and every host's own checks would still
## pass. So, for every declared frame story (`stories/codetracer_stories.nim`,
## surface `agent-harbor-sessions-bar`), at a laptop's (1440×900) and a wide
## window's (1920×1080) size and in both themes:
##
##   * **WEB** — what the browser drew, from the committed web layout record
##     (`src/tests/visual/agent-harbor-web-regions.json`, taken by
##     `ci/test/ctf-p1b-web-capture.sh`): the fit the line carries
##     (`data-ah-sb-fit`, the regions `sessions-bar-line-bottom` / `-top`,
##     which the `sessions-bar-frame` play check holds to the tabs drawn), the
##     line's width (the room the view measured, to the whole pixel, as the
##     view reads it), and the active tab's drawn width (`active-tab`).
##   * **GPUI** — the GPUI frame (`gpui/agent_harbor/ah_sessions_bar_frame`)
##     mounted in a real isonim-gpui shadow tree at the same size, read off
##     its render plan: the tabs each strip draws, in order, the chip's
##     count, the line's room and the active tab's drawn width.
##   * **TERMINAL** — the terminal frame (`tui/agent_harbor/ah_tui_sessions_bar_frame`)
##     mounted by the terminal story host at the laptop's and the wide
##     window's terminal sizes (180×56 and 240×67 cells), read off its nodes
##     the same way, in cells.
##
## Each host's drawing is held to the shared fit run at that host's own
## rooms with every tab at the width that host draws it (the reference
## below: the active tab at its drawn width, the others at the narrowest a
## line lets them shrink to and the widest a row gives them, the `+N`
## chip's room). Then the web's and GPUI's are compared with each other
## EXACTLY: the mode, the tab indexes on the line and on each row, and `+N`.
## The terminal, whose rooms and widths are cells and whose rows cap at two,
## is held to the same fit at its own cell rooms. At the bottom the web's
## line and GPUI's start and end within the layout test's pixel tolerance
## (`ctf_layout_judge.PxTolerance`): the room the tabs are fitted to starts
## where the status line's own words end, on both.
##
## The GPUI frame is also held, in process, to the two questions the GPUI
## window's layout test (`test_ctf_p1b_gpui_capture_matches_web_layout.nim`)
## asks of each declared region (`agent-harbor-regions.json`) and that need
## no compositor here, because the frame places every part at a pixel
## position: every element that carries a region's facts draws something
## (an element that draws nothing is a single colour in the window, which
## that test fails), and every edge a region declares in `px` is within
## `PxTolerance` of the web record's.
##
## The inbox group's width is taken off the line's room before the tabs are
## fitted, so each host's reference fit is given the group's width as that
## host drew it: the web's from its record (`sessions-bar-group`, the
## group's box on the line, measured as the view measures it, to the whole
## pixel above), GPUI's from the group it drew on the line. The web's and
## GPUI's groups are compared too: each ends where its line ends, and their
## widths are within the layout test's tolerance, so the room left for the
## tabs is the same on both. (The terminal draws no group yet; its fit is
## held to the reference with none.)
##
## This suite is in `src/frontend/tui/tests/` (the `tui` lane) because it
## needs all three hosts in one process and the `tui` lane is the one that
## links both isonim-tui and isonim-gpui's shim (`ci/lib/test-lane-files.sh`,
## the `gpui-shell` lane's note on the cross-front-end suites); the web side
## comes from the same committed record the GPUI region checks read
## (`test_ctf_p2c_gpui_process_switcher.nim`, `test_ctf_p2c_gpui_results.nim`).
##
## No mocks: the frame stories' own viewmodels over the committed synthetic
## fixture set, drawn by the real GPUI and terminal frames; the web side is
## the browser's own record. The second suite plants a disagreement into each
## side and requires it to be reported.
##
## Trap 13: every helper returns what it found; only the test bodies `check`.

import std/[json, math, os, strutils, unittest]

import isonim/core/owner
import isonim_gpui/renderer
from isonim_gpui/bindings import gpui_reset_tree

import ../agent_harbor/ah_tui_stories
import ../agent_harbor/ah_tui_canvas
from ../agent_harbor/ah_tui_session_views import TabMinCells, WrapTabCells
from ../agent_harbor/ah_tui_sessions_bar_frame import lineSpan, chipReserveCells,
  SessionsBarRowInsetCells, SessionsBarGapCells, ActiveTabFloorCells
import ../../gpui/agent_harbor/ah_sessions_bar_frame as gpuiFrame
from ../../gpui/agent_harbor/ah_theme import ahPalette
import ../../viewmodel/views/isonim_agent_harbor_sessions_bar_view as webBar
import ../../../../tools/stories/emit_storybook_stories
from ../../../tests/visual/agent_harbor/ctf_layout_judge import PxTolerance
import codetracer_embed
import headless_app/session_tabs
from ../../gpui/window_top_bar import gpuiTopBarLayout, GTopLayout, GTopSeg,
  GTopPart, gtTab, StripMarginPx
from ../../viewmodel/views/isonim_session_tabs_view import captionStripWebFitOf

const
  WebSizes = [("laptop", 1440, 900), ("wide", 1920, 1080)]
    ## The web's and GPUI's sizes, as `capture-storybook.mjs` names them.
  TerminalSizes = [("laptop", 180, 56), ("wide", 240, 67)]
    ## The same windows in the terminal's cells (`ah_tui_stories.sizesOf`).
  Themes = [(dmDark, "dark"), (dmLight, "light")]
  StoryIdPrefix = "codetracer-agent-harbor--"
  ViewPrefix = "agent-harbor-"

let repoRoot = currentSourcePath().parentDir.parentDir.parentDir.parentDir.parentDir
let recordPath = repoRoot / "src" / "tests" / "visual" / "agent-harbor-web-regions.json"
let gr = GpuiRenderer()

type
  Widths = object
    ## What a host counts each tab at, in its units: another tab's narrowest
    ## on the line and its width on a row, the active tab's drawn width
    ## (the same on both), the chip's room and the gap between neighbours.
    tabMin, tabWrap, active, chip, gap, floor: int

  HostFit = object
    ## One host's drawing of one frame.
    host: string
    drawn: string
      ## What it drew, as `sessionsBarFitText` writes a fit: the mode, the
      ## tabs on the line and on each row in the order drawn, `+N`.
    lineX, room, rowWidth: int
      ## Where its line starts and the room it gives the line and a row.
    group, groupEnd: int
      ## The inbox group's width on the line (0: none drawn), and where it
      ## ends (-1: none).
    widths: Widths
    tabs, active, rowCap: int
    overflow: SessionsBarOverflow
    rowsAllowed: bool
    hasLine: bool

proc referenceFit(f: HostFit): string =
  ## The shared fit at the host's own rooms, every tab at the width the host
  ## draws it, in `sessionsBarFitText`'s form.
  var mins, wraps: seq[int]
  for i in 0 ..< f.tabs:
    mins.add(if i == f.active: f.widths.active else: f.widths.tabMin)
    wraps.add(if i == f.active: max(f.widths.active, f.widths.tabWrap) else: f.widths.tabWrap)
  sessionsBarFitText(fitSessionsBar(SessionsBarFitInput(
    area: f.room, rowWidth: f.rowWidth, groupWidth: f.group, chipWidth: f.widths.chip,
    gap: f.widths.gap, tabMins: mins, tabWraps: wraps, activeIndex: f.active,
    overflow: f.overflow, rowCap: f.rowCap, rowsAllowed: f.rowsAllowed,
    activeFloor: f.widths.floor)))

proc fitText(mode: string; inline: seq[int]; rows: seq[seq[int]]; popup: int;
             chipAt: string; active: int): string =
  ## A drawing in `sessionsBarFitText`'s form: `chipAt` is where the `+N`
  ## menu opens from as drawn (`line`, `row`, `tab` or `none`), `active` the
  ## active tab's drawn width.
  var fit = SessionsBarFit(mode: parseEnum[SessionsBarFitMode](mode), inline: inline,
                           rows: rows, chip: chipAt in ["line", "row"],
                           chipRow: (if chipAt == "row": max(0, rows.len - 1) else: -1),
                           popupFromActive: chipAt == "tab", activeWidth: active)
  fit.popup.setLen(popup)
  sessionsBarFitText(fit)

proc frameStories(): seq[CodeTracerStory] =
  for s in agentHarborSection().stories:
    if s.surface == SessionsBarSurface: result.add s

proc storyFacts(fixture: string): tuple[tabs, active, tabMin, gap: int;
                                        setting: SessionsBarSetting] =
  ## The frame's sessions, as the story builds them for every host.
  var disposeRoot: proc()
  var facts: tuple[tabs, active, tabMin, gap: int; setting: SessionsBarSetting]
  createRoot proc(dispose: proc()) =
    disposeRoot = dispose
    let vm = createSessionsBarStoryVMs(fixture).sessions
    facts = (vm.tabs.len, vm.activeIndex, vm.tabMinWidth, vm.tabGap,
             sessionsBarStoryOf(fixture).setting)
  # Taking the root down releases the viewmodel built in it.
  disposeRoot()
  facts

# ---------------------------------------------------------------------------
# The web: the browser's record
# ---------------------------------------------------------------------------

proc webFitOf(capture: JsonNode; fixture: string): tuple[fit: HostFit; problems: seq[string]] =
  ## The web's drawing of one capture of the record.
  let facts = storyFacts(fixture)
  let regions = capture{"regions"}
  let viewportW = capture{"viewport"}{"width"}.getInt
  result.fit = HostFit(host: "web", tabs: facts.tabs, active: facts.active,
                       overflow: facts.setting.overflow,
                       rowCap: rowCapOf(terminal = false),
                       rowsAllowed: rowsAllowedOf(terminal = false, screenRows = 0),
                       rowWidth: viewportW - 2 * webBar.SessionsBarRowInsetPx)
  result.fit.groupEnd = -1
  let (name, rowsName) = case facts.setting.placement
                         of sbpBottom: ("sessions-bar-line-bottom", "sessions-bar-rows-bottom")
                         of sbpTop: ("sessions-bar-line-top", "sessions-bar-rows-top")
                         of sbpPanel: ("", "")
  if name.len == 0 or regions.isNil: return
  if regions.hasKey(name):
    let line = regions[name]
    result.fit.hasLine = true
    result.fit.drawn = line{"value"}.getStr
    result.fit.lineX = int(round(line["x"].getFloat))
    # The view measures its line to the whole pixel below
    # (`storybook_components.elementWidth`).
    result.fit.room = int(floor(line["w"].getFloat))
  elif regions.hasKey(rowsName):
    # Its tabs on rows, the line holds nothing and is not drawn; the rows
    # band carries the same fit. No room is recorded for the empty line,
    # and none is needed: forty tabs fit no line, so the fit wraps them
    # whatever the line's room (0 here).
    result.fit.hasLine = true
    result.fit.drawn = regions[rowsName]{"value"}.getStr
    result.fit.lineX = -1
    result.fit.room = 0
  else:
    result.problems.add "the web record has neither " & name & " nor " & rowsName
    return
  let group = regions{"sessions-bar-group"}
  if not group.isNil:
    # The view reads the group's drawn width rounded up
    # (`isonim_session_tabs_view.inboxGroupWidthPx`).
    result.fit.group = int(ceil(group["w"].getFloat - 0.001))
    result.fit.groupEnd = int(round(group["x"].getFloat + group["w"].getFloat))
  let active = regions{"active-tab"}
  if active.isNil:
    result.problems.add "the web record has no active tab"
    return
  result.fit.widths = Widths(tabMin: facts.tabMin, tabWrap: webBar.SessionsBarTabWrapPx,
                             active: int(round(active["w"].getFloat)),
                             chip: webBar.SessionsBarChipPx, gap: facts.gap,
                             floor: facts.tabMin)

# ---------------------------------------------------------------------------
# GPUI: the frame's render plan
# ---------------------------------------------------------------------------

type PlanBox = object
  x, y, w, h, parent: int
  facts: JsonNode
  node: JsonNode
    ## Its node of the render plan (its styles, text and children).
  placed: bool
    ## Its window position is known from the plan alone: it and every
    ## element above it are placed at a pixel offset (`position: absolute`),
    ## as the frame places its bands, lines, rows, tabs and chip. An element
    ## a flex layout places (the docked list's rows) is not.

proc planPx(n: JsonNode): int =
  let s = n.getStr
  if s.endsWith("px"): int(parseFloat(s[0 ..< ^2]) + 0.5) else: 0

proc planBoxes(n: JsonNode; ox, oy, parent: int; into: var seq[PlanBox];
               parentPlaced = true) =
  ## Every element with its window position: an absolutely placed element is
  ## its parent's position plus its own offset (the frame places every part).
  let st = n{"styles"}
  var (x, y) = (ox, oy)
  let absolute = st{"position"}.getStr == "absolute"
  if absolute:
    x += planPx(st{"left"})
    y += planPx(st{"top"})
  let me = into.len
  # The root (the frame's host) is the window itself, at its origin.
  let placed = parent < 0 or (parentPlaced and absolute)
  into.add PlanBox(x: x, y: y, w: planPx(st{"w"}), h: planPx(st{"h"}), parent: parent,
                   facts: n{"attributes"}, node: n, placed: placed)
  for c in n{"children"}.getElems: planBoxes(c, x, y, me, into, placed)

proc fact(b: PlanBox; name: string): string =
  if b.facts.kind != JObject: "" else: b.facts{"data-ah-" & name}.getStr

proc gpuiFitOf(fixture: string; w, h: int; mode: DesignMode;
               plant: proc(root: GpuiElement) = nil): HostFit =
  ## GPUI's drawing of one frame: mounted, read off the plan, taken down.
  ## `plant` changes the drawn tree before it is read (the controls).
  let facts = storyFacts(fixture)
  result = HostFit(host: "GPUI", tabs: facts.tabs, active: facts.active, groupEnd: -1,
                   overflow: facts.setting.overflow,
                   rowCap: rowCapOf(terminal = false),
                   rowsAllowed: rowsAllowedOf(terminal = false, screenRows = 0))
  gpui_reset_tree()
  let host = gr.createElement("div")
  var frame: SessionsBarFrame
  var disposeRoot: proc()
  createRoot proc(dispose: proc()) =
    disposeRoot = dispose
    frame = gr.mountSessionsBarFrame(host, fixture, ahPalette(mode), w, h)
  defer:
    frame.dispose()
    disposeRoot()
  if plant != nil: plant(frame.root)
  var boxes: seq[PlanBox]
  planBoxes(parseJson(gr.renderPlanJson(frame.root)), 0, 0, -1, boxes)
  var line = -1
  var rowStrips: seq[int]
  for i, b in boxes:
    if b.fact("sb-line").len > 0: line = i
    if b.fact("sb-row").len > 0: rowStrips.add i
  result.rowWidth = w - 2 * gpuiFrame.SessionsBarRowInsetPx
  result.widths = Widths(tabMin: facts.tabMin, tabWrap: gpuiFrame.SessionsBarTabWrapPx,
                         chip: gpuiFrame.SessionsBarChipPx, gap: facts.gap,
                         floor: facts.tabMin)
  if line < 0: return
  result.hasLine = true
  result.lineX = boxes[line].x
  result.room = boxes[line].w
  for b in boxes:
    if b.fact("sb-group") == "line" and b.parent == line:
      result.group = b.w
      result.groupEnd = b.x + b.w
  proc tabsOf(strip: int): seq[int] =
    var placed: seq[(int, int)]
    for b in boxes:
      if b.parent == strip and b.fact("sb-index").len > 0:
        placed.add (b.x, parseInt(b.fact("sb-index")))
    for a in 0 ..< placed.len:
      for c in a + 1 ..< placed.len:
        if placed[c][0] < placed[a][0]: swap(placed[a], placed[c])
    for (_, i) in placed: result.add i
  var rows: seq[seq[int]]
  for s in rowStrips: rows.add tabsOf(s)
  var chipAt = "none"
  for b in boxes:
    if b.fact("sb-index").len > 0 and b.fact("active") == "true": result.widths.active = b.w
    if b.fact("sb-chip").len > 0: chipAt = (if b.parent == line: "line" else: "row")
  if chipAt == "none":
    for b in boxes:
      if b.fact("sb-opens-menu").len > 0: chipAt = "tab"
  result.drawn = fitText(boxes[0].fact("sb-mode"), tabsOf(line), rows,
                         parseInt(boxes[0].fact("sb-popup")), chipAt, result.widths.active)

# ---------------------------------------------------------------------------
# The terminal: the frame's nodes
# ---------------------------------------------------------------------------

proc terminalFitOf(fixture: string; cols, rows: int; mode: DesignMode;
                   plant: proc(m: AhTuiMount) = nil): HostFit =
  ## The terminal's drawing of one frame, in cells.
  let m = mountAgentHarborStoryTui(SessionsBarSurface, fixture, cols, rows, mode)
  defer: m.dispose()
  if plant != nil: plant(m)
  let setting = m.sessionsBar.setting
  let vm = m.sessions
  result = HostFit(host: "terminal", tabs: vm.tabs.len, active: vm.activeIndex, groupEnd: -1,
                   overflow: setting.overflow, rowCap: rowCapOf(terminal = true),
                   rowsAllowed: rowsAllowedOf(terminal = true, screenRows = rows),
                   rowWidth: cols - 2 * SessionsBarRowInsetCells)
  result.widths = Widths(tabMin: TabMinCells, tabWrap: WrapTabCells,
                         chip: chipReserveCells(vm.tabs.len), gap: SessionsBarGapCells,
                         floor: ActiveTabFloorCells)
  let lines = m.view.all("sb-line")
  if lines.len != 1: return
  result.hasLine = true
  result.lineX = lines[0].col
  result.room = lines[0].width
  proc tabsOf(strip: AhNode): seq[int] =
    for t in strip.all("tab"): result.add parseInt(t.attr("sb-index"))
  var rowsDrawn: seq[seq[int]]
  for band in m.view.all("sb-band"):
    if band.attr("sb-band") in ["top-rows", "bottom-rows"]:
      for r in band.all("sb-row"): rowsDrawn.add tabsOf(r)
  for t in m.view.all("tab"):
    if t.attr("active") == "true": result.widths.active = t.width
  var chipAt = if lines[0].all("overflow").len > 0: "line" else: "none"
  for band in m.view.all("sb-band"):
    if band.attr("sb-band") in ["top-rows", "bottom-rows"] and band.all("overflow").len > 0:
      chipAt = "row"
  if chipAt == "none" and m.view.all("sb-opens-menu").len > 0: chipAt = "tab"
  result.drawn = fitText(m.view.attr("sb-mode"), tabsOf(lines[0]), rowsDrawn,
                         parseInt(m.view.attr("sb-popup")), chipAt, result.widths.active)

# ---------------------------------------------------------------------------
# The comparisons
# ---------------------------------------------------------------------------

proc againstReference(f: HostFit; at: string): seq[string] =
  ## A host's drawing against the shared fit at its own rooms and widths.
  if not f.hasLine: return
  if f.widths.active <= 0:
    return @[at & ": " & f.host & " draws no active tab"]
  let want = referenceFit(f)
  if f.drawn != want:
    result.add at & ": " & f.host & " drew `" & f.drawn & "`, the fit at its room " &
               $f.room & " (a row " & $f.rowWidth & ") with the active tab at its drawn " &
               $f.widths.active & " is `" & want & "`"

proc webAgainstGpui(web, gpui: HostFit; placement: SessionsBarPlacement;
                    at: string): seq[string] =
  ## The web's and GPUI's drawings of one frame: the same fit exactly, and
  ## at the bottom the same line within the layout test's pixel tolerance.
  if web.hasLine != gpui.hasLine:
    return @[at & ": the web " & (if web.hasLine: "draws" else: "does not draw") &
             " the bar's line and GPUI " & (if gpui.hasLine: "does" else: "does not")]
  if not web.hasLine: return
  if web.drawn != gpui.drawn:
    result.add at & ": the web drew `" & web.drawn & "` and GPUI `" & gpui.drawn & "`"
  # The inbox group, at the end of each line, about as wide on both: the
  # room left for the tabs is the same.
  let tolerance = int(PxTolerance)
  for f in [web, gpui]:
    if f.group <= 0:
      result.add at & ": " & f.host & " draws no inbox group on the bar's line"
    elif f.lineX >= 0 and abs(f.groupEnd - (f.lineX + f.room)) > 1:
      result.add at & ": " & f.host & "'s inbox group ends at " & $f.groupEnd &
                 ", not at its line's end " & $(f.lineX + f.room)
  if web.group > 0 and gpui.group > 0 and abs(web.group - gpui.group) > tolerance:
    result.add at & ": the inbox group is " & $web.group & "px on the web and " &
               $gpui.group & "px in GPUI, more than " & $tolerance & "px apart"
  if placement == sbpBottom and web.lineX >= 0:
    if abs(web.lineX - gpui.lineX) > tolerance or abs(web.room - gpui.room) > tolerance:
      result.add at & ": the bottom line starts at " & $web.lineX & " on the web (room " &
                 $web.room & ") and at " & $gpui.lineX & " in GPUI (room " & $gpui.room &
                 "), more than " & $tolerance & "px apart"

proc acrossHosts(story: CodeTracerStory; record: JsonNode;
                 plantGpui: proc(root: GpuiElement) = nil;
                 plantTerminal: proc(m: AhTuiMount) = nil;
                 plantWeb: proc(capture: JsonNode) = nil): tuple[problems: seq[string]; compared: int] =
  ## Every comparison of one story at both sizes in both themes.
  let sid = storybookId(agentHarborSection(), story)
  let setting = sessionsBarStoryOf(story.fixture).setting
  for k, (size, w, h) in WebSizes:
    let (_, cols, rows) = TerminalSizes[k]
    for (mode, theme) in Themes:
      let id = ViewPrefix & sid[StoryIdPrefix.len .. ^1] & "-" & size & "-" & theme
      var capture = record{id}
      if capture.isNil:
        result.problems.add id & ": the web record has no capture"
        continue
      if plantWeb != nil:
        capture = capture.copy
        plantWeb(capture)
      let (web, webProblems) = webFitOf(capture, story.fixture)
      for p in webProblems: result.problems.add id & ": " & p
      let gpui = gpuiFitOf(story.fixture, w, h, mode, plantGpui)
      let term = terminalFitOf(story.fixture, cols, rows, mode, plantTerminal)
      result.problems.add againstReference(web, id)
      result.problems.add againstReference(gpui, id)
      result.problems.add webAgainstGpui(web, gpui, setting.placement, id)
      result.problems.add againstReference(term, id & " (" & $cols & "x" & $rows & " cells)")
      if term.hasLine != web.hasLine:
        result.problems.add id & ": the terminal " &
          (if term.hasLine: "draws" else: "does not draw") & " the bar's line and the web " &
          (if web.hasLine: "does" else: "does not")
      inc result.compared
      echo "  ", id, ": web `", web.drawn, "` (group ", web.group, ") GPUI `", gpui.drawn,
           "` (group ", gpui.group, ") terminal `", term.drawn, "`"

let record = if fileExists(recordPath): parseJson(readFile(recordPath)){"captures"}
             else: newJObject()

suite "the sessions bar's fit agrees across the web, GPUI and the terminal":
  test "every frame story at a laptop's and a wide window's size, in both themes":
    let stories = frameStories()
    check stories.len == 9
    var problems: seq[string]
    var compared = 0
    for story in stories:
      let (p, n) = acrossHosts(story, record)
      problems.add p
      compared += n
    for p in problems: echo "  DIFFERS ", p
    check compared == stories.len * WebSizes.len * Themes.len
    check problems.len == 0

proc matchesFacts(el: GpuiElement; facts: JsonNode): bool =
  ## The story window's region match (`ah_story_window.matches`): every
  ## declared `data-ah-*` attribute present, with its value when one is given.
  for attr, want in facts.pairs:
    let have = getAttribute(el, attr)
    if have.len == 0 or (want.getStr.len > 0 and have != want.getStr): return false
  true

proc anyMatching(node: GpuiElement; facts: JsonNode): bool =
  if node.isNil: return false
  if node.matchesFacts(facts): return true
  for i in 0 ..< childCount(node):
    if anyMatching(nthChild(node, i), facts): return true
  false

proc anyWithin(node: GpuiElement; within, facts: JsonNode): bool =
  ## A match of `facts` under an element carrying `within`'s facts.
  if node.isNil: return false
  if node.matchesFacts(within): return node.anyMatching(facts)
  for i in 0 ..< childCount(node):
    if anyWithin(nthChild(node, i), within, facts): return true
  false

type DeclaredRegion = object
  ## One region of the declaration (`agent-harbor-regions.json`), as the
  ## GPUI story window reads it (`ah_story_window.readDeclaration`).
  name, pick: string
  gpui, within: JsonNode
    ## Its GPUI facts, and its `within`'s (nil: none).
  px: seq[string]
    ## The edges the layout test compares in pixels (`px`).

proc declaredRegions(): seq[DeclaredRegion] =
  ## Every declared region the layout test compares (not GPUI's own facts).
  for region in parseJson(readFile(repoRoot / "src" / "tests" / "visual" /
                                   "agent-harbor-regions.json"))["regions"]:
    if region{"gpuiOnly"}.getBool: continue
    var d = DeclaredRegion(name: region["name"].getStr, pick: region{"pick"}.getStr,
                           gpui: region["gpui"], within: region{"within"}{"gpui"})
    for edge in region{"px"}.getElems: d.px.add edge.getStr
    result.add d

proc captureIdOf(story: CodeTracerStory; size, theme: string): string =
  ## The capture id both layout records use for `story` at `size` in `theme`.
  let sid = storybookId(agentHarborSection(), story)
  ViewPrefix & sid[StoryIdPrefix.len .. ^1] & "-" & size & "-" & theme

proc framePlan(fixture: string; w, h: int; mode: DesignMode;
               plant: proc(root: GpuiElement) = nil): seq[PlanBox] =
  ## The GPUI frame's render plan, every element with its window position:
  ## mounted, read, taken down. `plant` changes the drawn tree before it is
  ## read (the controls).
  gpui_reset_tree()
  let host = gr.createElement("div")
  var frame: SessionsBarFrame
  var disposeRoot: proc()
  createRoot proc(dispose: proc()) =
    disposeRoot = dispose
    frame = gr.mountSessionsBarFrame(host, fixture, ahPalette(mode), w, h)
  defer:
    frame.dispose()
    disposeRoot()
  if plant != nil: plant(frame.root)
  planBoxes(parseJson(gr.renderPlanJson(frame.root)), 0, 0, -1, result)

proc boxMatches(b: PlanBox; facts: JsonNode): bool =
  ## `matchesFacts` over a plan box: every declared `data-ah-*` attribute
  ## present, with its value when one is given.
  if b.facts.kind != JObject: return false
  for attr, want in facts.pairs:
    let have = b.facts{attr}.getStr
    if have.len == 0 or (want.getStr.len > 0 and have != want.getStr): return false
  true

proc paints(n: JsonNode): bool =
  ## Whether a plan node, or anything under it, paints something: a ground,
  ## a border, an icon (a mask) or a picture, or text. One that paints
  ## nothing is a single colour in the window, which the layout test's
  ## blank-region check fails (`ctf_layout_judge`: "a region the layout
  ## reports but the window did not draw").
  let st = n{"styles"}
  if not st.isNil and st.kind == JObject:
    for key in ["bg", "mask_image", "background_image"]:
      if st{key}.getStr.len > 0: return true
    let border = st{"border_width"}.getStr
    if border.len > 0 and border notin ["0", "0px"]: return true
  if n{"text"}.getStr.strip.len > 0: return true
  if n{"tag"}.getStr in ["img", "svg"]: return true
  for c in n{"children"}.getElems:
    if c.paints: return true
  false

proc unpaintedRegions(boxes: seq[PlanBox]; regions: seq[DeclaredRegion]): seq[string] =
  ## The declared regions an element of the frame matches while painting
  ## nothing. Every match is held to it, not only the one the window picks:
  ## an element that carries a region's facts is one the window may report.
  for d in regions:
    for b in boxes:
      if b.boxMatches(d.gpui) and not b.node.paints:
        result.add "region " & d.name & " is reported by an element that draws nothing"
        break

proc px1(v: float): string = formatFloat(v, ffDecimal, 1)

proc pixelDifferences(boxes: seq[PlanBox]; regions: seq[DeclaredRegion]; web: JsonNode;
                      viewportH: int): seq[string] =
  ## Each region's `px` edges, GPUI's frame against the web record, as the
  ## layout test compares the window's capture (`PxTolerance`). The region
  ## is picked as the story window picks it: the first match in document
  ## order laid out with an area, or for `last-whole` the last one whose
  ## bottom is inside the window, with its index among those. A region whose
  ## matches are not all placed by the frame (a flex layout's rows, whose
  ## positions the plan does not hold) or that is read inside another
  ## (`within`) is left to the window's judge; so is one only one side has,
  ## which the presence check reports.
  for d in regions:
    if d.px.len == 0 or not d.within.isNil or web.isNil or not web.hasKey(d.name): continue
    var shown: seq[PlanBox]
    var known = true
    for b in boxes:
      if b.boxMatches(d.gpui):
        if not b.placed: known = false
        if b.w > 0 and b.h > 0: shown.add b
    if not known or shown.len == 0: continue
    var chosen = 0
    if d.pick == "last-whole":
      chosen = -1
      for i, b in shown:
        if b.y + b.h <= viewportH: chosen = i
    if chosen < 0: continue
    let g = shown[chosen]
    let w = web[d.name]
    if d.pick.len > 0 and w.hasKey("index") and w["index"].getInt != chosen:
      result.add "region " & d.name & " is match " & $chosen & " in GPUI and " &
                 $w["index"].getInt & " on the web"
    for edge in d.px:
      let have = float(case edge
                       of "x": g.x
                       of "y": g.y
                       of "w": g.w
                       else: g.h)
      let want = w{edge}.getFloat
      if abs(have - want) > PxTolerance:
        result.add "region " & d.name & ": " & edge & " is " & px1(have) & "px in GPUI, " &
                   px1(want) & "px on the web (tolerance " & $int(PxTolerance) & "px)"

proc regionChecks(story: CodeTracerStory; plant: proc(root: GpuiElement) = nil):
    tuple[blank, pixels: seq[string]; compared: int] =
  ## The two in-process checks of the window's judge over one story, at
  ## both sizes in both themes.
  let regions = declaredRegions()
  for (size, w, h) in WebSizes:
    for (mode, theme) in Themes:
      let id = captureIdOf(story, size, theme)
      let boxes = framePlan(story.fixture, w, h, mode, plant)
      for p in unpaintedRegions(boxes, regions): result.blank.add id & ": " & p
      for p in pixelDifferences(boxes, regions, record{id}{"regions"}, h):
        result.pixels.add id & ": " & p
      inc result.compared

suite "the sessions bar's GPUI frame draws the regions the web draws, and no others":
  # The GPUI window capture is judged region by region against the web
  # record (`test_ctf_p1b_gpui_capture_matches_web_layout.nim`), and a region
  # drawn on one side only fails it. That judge needs a window; this holds
  # the frames to the same declaration in process, as the process
  # switcher's suite does for its stories.
  test "each declared region is matched by its GPUI facts exactly when the web record has it":
    var declared: seq[(string, JsonNode, JsonNode)]
      ## Each region's name, its GPUI facts, and its `within`'s (nil: none).
    for region in parseJson(readFile(repoRoot / "src" / "tests" / "visual" /
                                     "agent-harbor-regions.json"))["regions"]:
      if region{"gpuiOnly"}.getBool: continue
      declared.add (region["name"].getStr, region["gpui"], region{"within"}{"gpui"})
    var problems: seq[string]
    var compared = 0
    for story in frameStories():
      let sid = storybookId(agentHarborSection(), story)
      for (size, w, h) in WebSizes:
        for (mode, theme) in Themes:
          let id = ViewPrefix & sid[StoryIdPrefix.len .. ^1] & "-" & size & "-" & theme
          let web = record{id}{"regions"}
          if web.isNil:
            problems.add id & ": the web record has no capture"
            continue
          gpui_reset_tree()
          let host = gr.createElement("div")
          var frame: SessionsBarFrame
          var disposeRoot: proc()
          let fixture = story.fixture
          createRoot proc(dispose: proc()) =
            disposeRoot = dispose
            frame = gr.mountSessionsBarFrame(host, fixture, ahPalette(mode), w, h)
          for (name, facts, within) in declared:
            inc compared
            # With `within`, only a match inside an element carrying its
            # facts counts, as the story window reads it.
            let drawn = if within.isNil: frame.root.anyMatching(facts)
                        else: frame.root.anyWithin(within, facts)
            if web.hasKey(name) and not drawn:
              problems.add id & ": region " & name & " is drawn only on web"
            elif drawn and not web.hasKey(name):
              problems.add id & ": region " & name & " is drawn only on gpui"
          frame.dispose()
          disposeRoot()
    for p in problems: echo "  REGION ", p
    check compared > 0
    check problems.len == 0

suite "the sessions bar's GPUI frame draws each region as the web does":
  # The window's judge (`test_ctf_p1b_gpui_capture_matches_web_layout.nim`)
  # fails a region that is a single colour in the window's frame, and a `px`
  # edge more than `PxTolerance` from the web's; it needs a compositor. The
  # frame places every band, line, row, tab and chip at a pixel position
  # computed in process, so both are asked of its render plan here.
  test "each region the GPUI frame reports draws something":
    var problems: seq[string]
    var compared = 0
    for story in frameStories():
      let (blank, _, n) = regionChecks(story)
      problems.add blank
      compared += n
    for p in problems: echo "  BLANK ", p
    check compared == frameStories().len * WebSizes.len * Themes.len
    check problems.len == 0

  test "each region's pixel-sized edges are the web's, within the layout test's tolerance":
    var problems: seq[string]
    var compared = 0
    for story in frameStories():
      let (_, pixels, n) = regionChecks(story)
      problems.add pixels
      compared += n
    for p in problems: echo "  PIXELS ", p
    check compared == frameStories().len * WebSizes.len * Themes.len
    check problems.len == 0

suite "the sessions bar's cross-host comparison can fail":
  # Each plant changes ONE host's drawing of a frame whose three drawings
  # agree, and the comparison must name that host.
  proc storyOf(fixture: string): CodeTracerStory =
    for s in frameStories():
      if s.fixture == fixture: return s

  test "the unplanted frame agrees":
    check acrossHosts(storyOf("bottom-popup"), record).problems.len == 0

  test "GPUI drawing one more tab behind +N is reported against the web and the fit":
    let (problems, _) = acrossHosts(storyOf("bottom-popup"), record,
      plantGpui = proc(root: GpuiElement) =
        gr.setAttribute(root, "data-ah-sb-popup",
                        $(parseInt(getAttribute(root, "data-ah-sb-popup")) + 1)))
    let all = problems.join(" ")
    check "GPUI drew" in all
    check "the web drew" in all and "and GPUI" in all

  test "the web counting the active tab narrower is reported against the fit":
    # The record as a web fit that counted the active tab as any other tab
    # would have left it: its +N one fewer, its line holding one more tab.
    let (problems, _) = acrossHosts(storyOf("bottom-popup"), record,
      plantWeb = proc(capture: JsonNode) =
        for name in ["sessions-bar-line-bottom"]:
          let line = capture["regions"][name]
          let text = line["value"].getStr
          let at = text.rfind("popup=")
          let after = text.find(' ', at)
          let popup = parseInt(text[at + "popup=".len ..< after])
          line["value"] = %(text[0 ..< at] & "popup=" & $(popup - 1) & text[after .. ^1]))
    let all = problems.join(" ")
    check "web drew" in all
    check "and GPUI" in all

  test "the terminal giving its line less room than it fitted is reported against the fit":
    let (problems, _) = acrossHosts(storyOf("bottom-popup"), record,
      plantTerminal = proc(m: AhTuiMount) =
        let line = m.view.first("sb-line")
        line.width -= 40)
    check "terminal drew" in problems.join(" ")

  test "the bottom line starting elsewhere in GPUI is reported":
    let (problems, _) = acrossHosts(storyOf("bottom"), record,
      plantGpui = proc(root: GpuiElement) =
        proc find(n: GpuiElement): GpuiElement =
          if getAttribute(n, "data-ah-sb-line").len > 0: return n
          for i in 0 ..< childCount(n):
            let f = find(nthChild(n, i))
            if not f.isNil: return f
        let line = find(root)
        gr.setStyle(line, "left", "338px"))
    check "the bottom line starts at" in problems.join(" ")

  test "a region GPUI reports with nothing drawn in it is reported":
    # The line keeps its facts and its place, and loses what it draws.
    let (blank, _, _) = regionChecks(storyOf("bottom-popup"),
      plant = proc(root: GpuiElement) =
        proc find(n: GpuiElement): GpuiElement =
          if getAttribute(n, "data-ah-sb-line").len > 0: return n
          for i in 0 ..< childCount(n):
            let f = find(nthChild(n, i))
            if not f.isNil: return f
        let line = find(root)
        while childCount(line) > 0: gr.removeChild(line, nthChild(line, 0)))
    check "region sessions-bar-line-bottom is reported by an element that draws nothing" in
      blank.join(" ")

  test "a tab GPUI draws wider than the web's is reported":
    let (_, pixels, _) = regionChecks(storyOf("bottom-popup"),
      plant = proc(root: GpuiElement) =
        proc find(n: GpuiElement): GpuiElement =
          if getAttribute(n, "data-ah-session-tab").len > 0 and
             getAttribute(n, "data-ah-active") == "false": return n
          for i in 0 ..< childCount(n):
            let f = find(nthChild(n, i))
            if not f.isNil: return f
        gr.setStyle(find(root), "width", $(160 + int(PxTolerance) + 1) & "px"))
    check "region inactive-tab-first: w is 163.0px in GPUI, 160.0px on the web" in
      pixels.join(" ")

  test "GPUI's inbox group not at its line's end, or narrower than the web's, is reported":
    let (problems, _) = acrossHosts(storyOf("bottom"), record,
      plantGpui = proc(root: GpuiElement) =
        proc find(n: GpuiElement): GpuiElement =
          if getAttribute(n, "data-ah-sb-group") == "line": return n
          for i in 0 ..< childCount(n):
            let f = find(nthChild(n, i))
            if not f.isNil: return f
        let group = find(root)
        gr.setStyle(group, "width", "40px"))
    let all = problems.join(" ")
    check "inbox group ends at" in all
    check "px on the web and" in all


# ---------------------------------------------------------------------------
# The caption strip: CodeTracer's own session tabs in the top bar. The web
# measures its strip and fits it (`isonim_session_tabs_view
# .captionStripWebFitOf`), GPUI's caption bar fits the room it lays out
# (`window_top_bar.gpuiTopBarLayout`); both build the fit's inputs with the
# caption strip's one builder (`sessions_bar_fit.captionStripFitInput`). Given
# the same room, the two must put every tab in the same place: the same tabs
# on the line, on each row, and behind the chip.

type CaptionPlacement = object
  line: seq[int]
  rows: seq[seq[int]]
  hidden: seq[int]

proc captionTabs(n, active: int): seq[SessionTabView] =
  for i in 0 ..< n:
    result.add SessionTabView(title: "session " & $i, active: i == active,
                              closable: true)

proc gpuiPlacementOf(lay: GTopLayout): CaptionPlacement =
  ## The tabs GPUI's layout drew, read off its segments: the line's left to
  ## right, each row's (top to bottom) left to right.
  var rowYs: seq[int]
  var rowTabs: seq[seq[(int, int)]]
  var lineTabs: seq[(int, int)]
  for s in lay.segs:
    if s.part != gtTab: continue
    if s.rect.y >= lay.band.y:
      lineTabs.add (s.rect.x, s.index)
    else:
      var k = rowYs.find(s.rect.y)
      if k < 0:
        rowYs.add s.rect.y
        rowTabs.add @[]
        k = rowYs.high
      rowTabs[k].add (s.rect.x, s.index)
  proc ordered(xs: seq[(int, int)]): seq[int] =
    var v = xs
    for i in 1 ..< v.len:
      var j = i
      while j > 0 and v[j - 1][0] > v[j][0]:
        swap(v[j - 1], v[j])
        dec j
    for (_, i) in v: result.add i
  result.line = ordered(lineTabs)
  var order = newSeq[int](rowYs.len)
  for i in 0 ..< order.len: order[i] = i
  for i in 1 ..< order.len:
    var j = i
    while j > 0 and rowYs[order[j - 1]] > rowYs[order[j]]:
      swap(order[j - 1], order[j])
      dec j
  for k in order: result.rows.add ordered(rowTabs[k])
  result.hidden = lay.hiddenTabs

proc webPlacementOf(fit: SessionsBarFit): CaptionPlacement =
  CaptionPlacement(line: fit.inline, rows: fit.rows, hidden: fit.popup)

proc captionDisagreements(webFit: proc(n, active, stripWidth, rowWidth,
                                       addWidth: int): SessionsBarFit):
    tuple[problems: seq[string], compared: int] =
  ## Every case where the web's fit, given the room GPUI's caption bar gave
  ## its strip, would place a tab elsewhere than GPUI drew it.
  for n in [2, 3, 5, 8, 12, 20, 40]:
    for width in countup(560, 2560, 40):
      let active = n div 2
      let lay = gpuiTopBarLayout(newMenuVM(nativeFrontEndMenu("calc")),
                                 newOmnibarVM(), captionTabs(n, active), width,
                                 canAddTab = true)
      inc result.compared
      # The web's strip starts after the caption bar's gap before it, the
      # room GPUI keeps as its reserved margin.
      let fit = webFit(n, active, lay.stripRoom - StripMarginPx,
                       width - 2 * SessionsBarRowInsetPx, lay.addRoom)
      let gpui = gpuiPlacementOf(lay)
      let web = webPlacementOf(fit)
      if gpui != web:
        result.problems.add $n & " tabs at " & $width & "px: GPUI drew " &
          $gpui & ", the web's fit " & $web

suite "the caption strip's fit agrees across the web and GPUI":
  test "for the same room, the web's fit puts every tab where GPUI's caption bar does":
    let (problems, compared) = captionDisagreements(
      proc(n, active, stripWidth, rowWidth, addWidth: int): SessionsBarFit =
        captionStripWebFitOf(n, active, stripWidth, rowWidth, addWidth))
    for p in problems: echo "  CAPTION ", p
    check compared > 300
    check problems.len == 0

  test "a web fit that counted the old 2px gap is reported":
    # Before the caption strip's one builder, the web counted 2px between its
    # tabs while its stylesheet drew 6px.
    var planted = CaptionStripPx
    planted.gap = 2
    let (problems, _) = captionDisagreements(
      proc(n, active, stripWidth, rowWidth, addWidth: int): SessionsBarFit =
        captionStripFitOf(planted, n, active, area = stripWidth,
          rowWidth = rowWidth, addWidth = addWidth,
          chipWidth = SessionsBarChipPx + SessionsBarChipGapPx,
          rowCap = rowCapOf(terminal = false),
          rowsAllowed = rowsAllowedOf(terminal = false, 0)))
    check problems.len > 0
