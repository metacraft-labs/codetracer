## test_ctf_p1b_gpui_views_cover_web_states.nim — CTF-P1b: **every web story
## of CodeTracer as an Agent Harbor front-end has a GPUI rendering of the
## same viewmodel state.**
##
## The stories are not listed here. They are read from their one
## declaration, `stories/codetracer_stories.nim` (`codeTracerStorySections`),
## the list StoryBook's generated story files and the IsoNim Editor are both
## built from, and their StoryBook ids are computed by the generator's own
## `storybookId`. So a story added to the web is a story this suite renders
## on the day it is declared, and a story whose surface has no GPUI view
## fails here BY ITS STORYBOOK ID -- it is not skipped.
##
## For every story of the `CodeTracer/Agent Harbor` section, at each of the
## design brief's named sizes (laptop 1440×900, panel 760×640, sidebar
## 360×900; a story that draws a whole window, the sessions bar's frames, at
## a laptop's and a wide window's, 1920×1080) and in both colour modes:
##
##   * `mountAgentHarborStoryGpui` mounts it in a real isonim-gpui shadow
##     tree (the shim loaded in process; no window). It builds the viewmodel
##     with the SAME constructor the web mount uses (`agent_harbor_stories`),
##     so the GPUI view and the web view show one state;
##   * the drawn tree is then read back through its `data-ah-*` facts and
##     compared with that viewmodel, value by value: the load state; which
##     tabs a strip draws (one line: the viewmodel's `singleLine.visible`,
##     the `+N` chip its `overflow`; several lines: every tab), their order,
##     labels, attention and the active one; the list's groups, folded nodes
##     and rows, each row's and initiative node's progress pie (CTF-P1d) on
##     the fill drawn under it; the initiative bar's tabs, recording buttons, popup,
##     sessions started elsewhere and inbox position; the initiatives' rows,
##     selection, each initiative's own pie (CTF-P1d: its row's, on the
##     row's fill, no `n/m · p%` on its line, its milestones in its tooltip)
##     and session lines; the progress panel's milestones by
##     group; the fleet's filters, counts, rows, selection and unfolded
##     activity; and the error a failing source reported.
##
## A story whose surface is not drawn is a failure naming its id; a view that
## draws a different state (another tab active, a row missing, the overflow
## miscounted) is a failure naming the story, the size and the mode.
##
## No mocks: the viewmodels read the committed synthetic fixture set through
## the production data-source seam, and the renderer is isonim-gpui's own.
##
## Trap 13 / §29 (`Verification-Harness-Traps.md`): every helper that calls
## `check` is a template; the procs return the mismatches they found.

import std/[json, math, options, os, sequtils, sets, strutils, tables, unittest]
import ../../../common/assertion_tally

import isonim/core/owner
import isonim_gpui/renderer
from isonim_gpui/bindings import gpui_reset_tree

import ../../stories/codetracer_stories
import ../../test_support/agent_harbor_pending_views
import ../../../../tools/stories/emit_storybook_stories
import ../agent_harbor/ah_stories
import ../agent_harbor/ah_suggested_actions
import ../agent_harbor/[ah_control_center, ah_gaze_mark, ah_process_switcher]
import ../agent_harbor/ah_session_views
from ../agent_harbor/ah_initiative_panels import drawInitiativesPanel
import ../agent_harbor/ah_fleet_panel
import ../agent_harbor/ah_composer
import ../agent_harbor/ah_session_activity
import ./ctf_p3_gpui_cover
from ../agent_harbor/ah_theme import textWidth, CaptionPx, InsetPx
from ../chrome import contrastRatio
from ../window_top_bar import GInboxGroup, inboxGroupWidthPx
from ../../viewmodel/viewmodels/agent_harbor_sessions_bar_words import inboxGroupStateOf
import nim_agents_isonim_viewmodels/agent_harbor/session_timeline_vm
from ../../viewmodel/viewmodels/agent_harbor_activity_words import runningLineId,
  runningStripText, showsUnseenChip
from ../../styles/agent_harbor_palette import timelineInk
import ../../viewmodel/agent_harbor_activity_cards
import ../../viewmodel/viewmodels/agent_activity_feed
import nim_agents/agent_harbor/fleet_records
from nim_agents_isonim_viewmodels/agent_harbor/tab_layout import nil
import nim_agents_isonim_viewmodels/agent_harbor/[fleet_vm, session_tabs_vm,
  initiative_tabs_vm, initiatives_vm, initiative_progress_vm, data_source, fixture_source]
from ../../viewmodel/views/agent_harbor_words import tabLabelOf, filterCount,
  activityLineIsError, countsFloor, HiddenSummary, HiddenSeverity, hsNone,
  hiddenSessions, hiddenBarTabs, chipTitle, chipPie, groupTooltip, initiativeTooltip

const
  AgentHarborSectionTitle = "CodeTracer/Agent Harbor"
  Sizes = [("laptop", 1440, 900), ("panel", 760, 640), ("sidebar", 360, 900)]
  FrameSizes = [("laptop", 1440, 900), ("wide", 1920, 1080)]
    ## A whole window's sizes, for the stories that draw one (the sessions
    ## bar's frames): a window is not drawn at a panel's or a sidebar's size.
  Modes = [dmDark, dmLight]
  MinimumStories = 59 + 21
    ## The section's stories at CTF-P2a's landing (9 fleet, 11 session tabs,
    ## 10 session list, 12 initiative tabs, 8 initiatives, 9 progress), and
    ## CTF-P2b's 21 of the session activity timeline. A floor, so a
    ## declaration that silently lost its stories cannot pass by rendering
    ## nothing.
  MinimumChangesInboxStories = 62
    ## The Changes panel's and the Inbox's stories (25 Changes, 13 Inbox,
    ## 24 item pages, the three keyboard stories among them), counted apart: a floor on the
    ## whole section would let these be lost while other stories were
    ## added.

var countedAssertions = 0
template ck(cond: untyped) =
  inc countedAssertions
  check cond

# ---------------------------------------------------------------------------
# Reading the drawn tree
# ---------------------------------------------------------------------------

proc collect(node: GpuiElement; name: string; into: var seq[GpuiElement]) =
  if node.isNil: return
  if getAttribute(node, name).len > 0: into.add node
  for i in 0 ..< childCount(node): collect(nthChild(node, i), name, into)

proc all(root: GpuiElement; attr: string): seq[GpuiElement] =
  ## Every element under `root` (itself included) carrying `data-ah-<attr>`,
  ## in document order.
  collect(root, "data-ah-" & attr, result)

proc values(root: GpuiElement; attr: string): seq[string] =
  for e in root.all(attr): result.add getAttribute(e, "data-ah-" & attr)

proc attr(e: GpuiElement; name: string): string = getAttribute(e, "data-ah-" & name)

proc first(root: GpuiElement; name: string): GpuiElement =
  let found = root.all(name)
  if found.len > 0: found[0] else: nil

const DrawnTextFacts = [
  "label", "title", "summary", "headline", "executive-summary", "status", "meta",
  "progress", "source", "counts", "detail", "age", "activity", "origin", "more",
  "inbox-position", "elsewhere-label", "frame-title", "caveat", "failure", "error",
  "button", "waiting-count"]
  ## The `data-ah-*` facts that name a text the element draws. The checks
  ## below compare these facts with the viewmodel; `drawnTextProblems` holds
  ## every one of them to the text actually drawn under its element, so a
  ## view that tags one word and draws another is a mismatch too -- the facts
  ## are read off the drawing, not trusted beside it.

proc drawnText(e: GpuiElement): string =
  ## The text `e` draws: its text nodes' contents, in document order.
  if childCount(e) == 0: return textContent(e)
  for i in 0 ..< childCount(e): result.add drawnText(nthChild(e, i))

proc drawnTextProblems(root: GpuiElement): seq[string] =
  for fact in DrawnTextFacts:
    for e in root.all(fact):
      let drawn = e.drawnText
      if drawn != e.attr(fact):
        result.add "a " & fact & " says '" & e.attr(fact) & "' but draws '" & drawn & "'"

proc expect(problems: var seq[string]; what: string; drawn, wanted: auto) =
  if drawn != wanted:
    problems.add what & ": drawn " & $drawn & ", the viewmodel says " & $wanted

# ---------------------------------------------------------------------------
# Per surface: the drawn tree against the viewmodel
# ---------------------------------------------------------------------------

proc commonState(view: GpuiElement; state: AsyncState; error: string;
                 problems: var seq[string]) =
  if state == asError:
    var shown = false
    for e in view.all("error"):
      if error in e.attr("error"): shown = true
    if not shown: problems.add "the error the source reported (" & error & ") is not drawn"
  if state in {asIdle, asLoading}:
    problems.expect("loading notice", view.values("notice").contains("loading"), true)

proc severityOf(failed, waiting: bool): string =
  ## What a `+N` chip says of what it hides, by the brief's rule written out
  ## here: a failure over a wait over nothing.
  if failed: "failed" elif waiting: "needs-input" else: "none"

proc saysShare(words: string): bool =
  ## Whether `words` print a count or a share the pie now shows: a `%`, or
  ## a number, `/` and a number (`3/19`).
  if '%' in words: return true
  for i in 1 ..< words.high:
    if words[i] == '/' and words[i - 1] in Digits and words[i + 1] in Digits: return true

proc pieProblems(e: GpuiElement; pie: ProgressPie; ground: string; p: AhPalette;
                 at: string): seq[string] =
  ## One site's drawn pie against the viewmodel's `pie` (CTF-P1d): the
  ## same role, the same share (or unknown), the same words as its
  ## accessible name, its shape, the inks the palette resolves for `ground`
  ## -- so a view that recomputes a pie, or draws another item's, differs.
  let pies = e.all("pie")
  if pies.len != 1:
    return @[at & " draws " & $pies.len & " pies, not one"]
  let d = pies[0]
  result.expect("pie role at " & at, d.attr("pie"), $pie.role)
  result.expect("pie share at " & at, d.attr("pie-fraction"),
                if pie.known: pie.pieStopPercent else: "unknown")
  result.expect("pie words at " & at, d.attr("pie-label"), pie.label)
  result.expect("pie name at " & at, getAttribute(d, "aria-label"), pie.label)
  result.expect("pie shape at " & at, d.attr("pie-shape"), $pie.pieShapeOf)
  let inks = p.pieInks(pie.role, ground)
  result.expect("pie inks at " & at, (d.attr("pie-wedge"), d.attr("pie-ground")),
                (inks.wedge, ground))

proc tabPieProblems(e: GpuiElement; pie: ProgressPie; active: bool; p: AhPalette;
                    at: string): seq[string] =
  ## A tab's pie (its state and share, on the tab's own ground), and no
  ## count or share printed on the tab: an initiative's `n/m` is in its
  ## tooltip now.
  result = pieProblems(e, pie, p.pieGroundColour(tabPieGround(active)), p, at)
  if e.all("progress").len > 0:
    result.add at & " still prints its progress"
  let label = e.first("label")
  if not label.isNil and saysShare(label.attr("label")):
    result.add at & "'s label says a share: " & label.attr("label")

var chipPies, chipsBare = 0
  ## The `+N` chips compared, with a pie and with none: the suite's floor.

proc chipPieProblems(view: GpuiElement; h: HiddenSummary; open: bool; p: AhPalette;
                     at: string): seq[string] =
  ## A strip's `+N` chip (CTF-P1d): one pie when a hidden tab failed or
  ## waits -- the most severe one's role (a failure the error role, a wait
  ## the warning role, written out here), the unknown shape with no wedge
  ## (a chip has no progress), named by the chip's words (`chipTitle`), in
  ## the inks of the pie ground that is the fill drawn under it -- and none
  ## when nothing hidden waits or failed; never the old status mark.
  let chips = view.all("overflow")
  if chips.len != 1:
    return @[at & ": " & $chips.len & " +N chips, not one"]
  let chip = chips[0]
  if chip.all("mark").len > 0:
    result.add at & " still draws a status mark"
  let pies = chip.all("pie")
  let want = chipPie(h, "tab", "tabs")
  if h.severity == hsNone:
    inc chipsBare
    if want.isSome: result.add at & ": chipPie draws a pie for a chip hiding nothing that asks"
    if pies.len > 0: result.add at & " draws " & $pies.len & " pies hiding nothing that asks"
    return
  inc chipPies
  if want.isNone:
    return result & @[at & ": chipPie draws nothing for " & $h.severity]
  let role = if h.severity == hsFailed: prError else: prWarning
  result.expect("chip pie role at " & at, $want.get.role, $role)
  # The fill the chip is drawn on, written out here rather than read from
  # the view's choice (`chipPieGround`): no fill at rest, so the window;
  # the tertiary surface while its menu is open (`.overflow-open
  # .ah-tab-overflow-count`). The pie's inks must be those of the pie's
  # ground that IS that fill, at the 3.3:1 ink floor (`PieInkFloor`) against
  # it. The frame's pixels are held to the same in the layout check
  # (`ctf_layout_judge.chipPieInkProblems`).
  let fill = if open: p.tertiary else: p.ground
  var ground = -1
  for g in PieGround:
    if p.pieGroundColour(g) == fill:
      ground = ord(g)
      break
  if ground < 0:
    result.add at & "'s fill " & fill & " is none of the pie's grounds"
  result.add pieProblems(chip, want.get, fill, p, at)
  if pies.len == 1:
    let ratio = contrastRatio(pies[0].attr("pie-wedge"), fill)
    if ratio < PieInkFloor:
      result.add at & "'s pie ink " & pies[0].attr("pie-wedge") & " is " &
                 formatFloat(ratio, ffDecimal, 2) & ":1 on its fill " & fill &
                 ", under the " & $PieInkFloor & ":1 floor"
  if pies.len == 1:
    result.expect("chip pie share at " & at, pies[0].attr("pie-fraction"), "unknown")
    result.expect("chip pie shape at " & at, pies[0].attr("pie-shape"), $psUnknown)
    result.expect("chip pie name at " & at, getAttribute(pies[0], "aria-label"),
                  chipTitle(h, "tab", "tabs"))

type MenuPieCount = object
  ## The dropdown items that drew their one pie, per menu, and how many of
  ## them were the active item: the suite's floor, so a run whose items lost
  ## their pies fails it as well as each item's own check.
  strip, bar, elsewhere, active: int

var menuPies: MenuPieCount

proc menuPieProblems(item: GpuiElement; pie: ProgressPie; active: bool; p: AhPalette;
                     at: string): seq[string] =
  ## A dropdown item (CTF-P1d: the strips' `+N` menus, the sessions-elsewhere
  ## menu): one pie, its role, share and words the viewmodel's (`pie`), in
  ## the inks of the pie ground that is the fill drawn under the item, at the
  ## 3.3:1 ink floor (`PieInkFloor`) against it; no `n/m` or `%` in the
  ## item's words; never the old status mark.
  if item.all("mark").len > 0:
    result.add at & " still draws a status mark"
  if saysShare(item.drawnText):
    result.add at & " prints a count or a share: " & item.drawnText
  # The fill under the item, written out here rather than read from the
  # view's choice (`menuItemPieGround`): the dropdown is the window's own
  # surface (`dropdown-surface-chrome()`, surface-primary-default), and the
  # active item is drawn in its tab's colours (`.session-tab-overflow-item
  # .active`). The frame's pixels are held to the same in the layout check
  # (`ctf_layout_judge.menuPieInkProblems`).
  let fill = if active: p.activeTab else: p.ground
  var ground = -1
  for g in PieGround:
    if p.pieGroundColour(g) == fill:
      ground = ord(g)
      break
  if ground < 0:
    result.add at & "'s fill " & fill & " is none of the pie's grounds"
  result.add pieProblems(item, pie, fill, p, at)
  let pies = item.all("pie")
  if pies.len == 1:
    let ratio = contrastRatio(pies[0].attr("pie-wedge"), fill)
    if ratio < PieInkFloor:
      result.add at & "'s pie ink " & pies[0].attr("pie-wedge") & " is " &
                 formatFloat(ratio, ffDecimal, 2) & ":1 on its fill " & fill &
                 ", under the " & $PieInkFloor & ":1 floor"
  if active: inc menuPies.active

type LinePieCount = object
  ## The session lines that drew their one pie: under an initiative of the
  ## Initiatives panel (alone and in the control center), per row ground,
  ## and in a popup; and the popup headers compared. The suite's floor.
  panel, band, selected, popup, headers: int

var linePies: LinePieCount

type InitiativePieCount = object
  ## The initiatives' own lines that drew their one pie, per row ground
  ## (alone and in the control center). The suite's floor.
  panel, band, selected: int

var initiativePies: InitiativePieCount

proc fillPieProblems(e: GpuiElement; pie: ProgressPie; fill: string; p: AhPalette;
                     at: string): seq[string] =
  ## `e`'s one pie against `pie`, on `fill`, the colour written out by the
  ## caller as the fill drawn under it: that fill must be one of the pie's
  ## grounds, and the pie's ink holds the 3.3:1 ink floor (`PieInkFloor`)
  ## against it. The frame's pixels are held to the same in the layout check
  ## (`ctf_layout_judge.linePieInkProblems`).
  var ground = -1
  for g in PieGround:
    if p.pieGroundColour(g) == fill:
      ground = ord(g)
      break
  if ground < 0:
    result.add at & "'s fill " & fill & " is none of the pie's grounds"
  result.add pieProblems(e, pie, fill, p, at)
  let pies = e.all("pie")
  if pies.len == 1:
    let ratio = contrastRatio(pies[0].attr("pie-wedge"), fill)
    if ratio < PieInkFloor:
      result.add at & "'s pie ink " & pies[0].attr("pie-wedge") & " is " &
                 formatFloat(ratio, ffDecimal, 2) & ":1 on its fill " & fill &
                 ", under the " & $PieInkFloor & ":1 floor"

proc sessionLineProblems(line: GpuiElement; item: SessionItem; fill: string; p: AhPalette;
                         at: string): seq[string] =
  ## One session line (CTF-P1d: under an initiative, or in its popup): one
  ## pie, the session's (`SessionItem.pie`), on `fill`; its title and status
  ## word still drawn (they change in a later step); never the old mark.
  if line.all("mark").len > 0:
    result.add at & " still draws a status mark"
  result.expect("status word at " & at, line.values("status"), @[item.statusLabel])
  result.expect("title at " & at, line.values("title"), @[item.title])
  result.add fillPieProblems(line, item.pie, fill, p, at)

proc checkSessionTabs(view: GpuiElement; vm: SessionTabStripVM; mode = dmDark): seq[string] =
  result.expect("state", view.attr("state"), stateName(vm.state.val))
  commonState(view, vm.state.val, vm.error.val, result)
  if vm.state.val != asReady: return
  let tabs = vm.tabs
  if tabs.len == 0:
    result.expect("empty notice", view.values("notice"), @["empty"])
    return
  var wanted: seq[string]
  var overflow: seq[int]
  if vm.mode.val == tsmMultiLine:
    for t in tabs: wanted.add t.id
  else:
    let layout = vm.singleLine
    for i in layout.visible: wanted.add tabs[i].id
    overflow = layout.overflow
  let drawn = view.all("tab")
  var ids, labels, attention, wantedLabels, wantedAttention: seq[string]
  var active = ""
  for e in drawn:
    ids.add e.attr("tab")
    labels.add e.first("label").attr("label")
    attention.add e.attr("attention")
    if e.attr("active") == "true": active = e.attr("tab")
  for id in wanted:
    for t in tabs:
      if t.id == id:
        wantedLabels.add tabLabelOf(t)
        wantedAttention.add $t.attention
  result.expect("tabs", ids, wanted)
  result.expect("tab labels", labels, wantedLabels)
  result.expect("tab attention", attention, wantedAttention)
  result.expect("active tab", active, vm.activeId.val)
  # Each drawn tab's pie, read from its session.
  let p = ahPalette(mode)
  for e in drawn:
    for t in tabs:
      if t.id == e.attr("tab"):
        result.add tabPieProblems(e, t.pie, t.active, p, "tab " & t.shortId)
  result.expect("+N chip", view.values("overflow"),
                if overflow.len > 0: @[$overflow.len] else: @[])
  var failed, waiting = false
  for i in overflow:
    failed = failed or tabs[i].attention == saFailed
    waiting = waiting or tabs[i].attention == saNeedsInput
  result.expect("+N chip's status", view.values("overflow-severity"),
                if overflow.len > 0: @[severityOf(failed, waiting)] else: @[])
  if overflow.len > 0:
    var attentions: seq[SessionAttention]
    for i in overflow: attentions.add tabs[i].attention
    result.add chipPieProblems(view, hiddenSessions(attentions), vm.overflowOpen.val, p,
                               "the strip's +N")
  var menuItems: seq[string]
  let menu = view.first("menu")
  if menu != nil: menuItems = menu.values("menu-item")
  var wantedMenu: seq[string]
  if vm.overflowOpen.val:
    for i in overflow: wantedMenu.add tabs[i].id
  result.expect("overflow menu", menuItems, wantedMenu)
  # Each menu item's pie, read from its session.
  if menu != nil:
    for item in menu.all("menu-item"):
      for t in tabs:
        if t.id == item.attr("menu-item"):
          if item.all("pie").len == 1: inc menuPies.strip
          result.add menuPieProblems(item, t.pie, t.active, p, "menu item " & t.shortId)

type ListPieCount = object
  ## The session list's pies compared: rows on the panel and on the
  ## selected row, rail rows likewise, and initiative nodes. The suite's
  ## floor.
  rowPanel, rowSelected, railPanel, railSelected, nodes: int

var listPies: ListPieCount

proc checkSessionList(view: GpuiElement; vm: SessionTabStripVM; mode = dmDark): seq[string] =
  result.expect("state", view.attr("state"), stateName(vm.state.val))
  result.expect("layout", view.attr("mode"), $vm.mode.val)
  let collapsed = vm.mode.val == tsmSidebar and vm.collapsed.val
  result.expect("collapsed", view.attr("collapsed"), $collapsed)
  commonState(view, vm.state.val, vm.error.val, result)
  if vm.state.val != asReady: return
  if vm.tabs.len == 0:
    result.expect("empty notice", view.values("notice"), @["empty"])
    return
  let headers = vm.grouped.val and not collapsed
  var groups, folded, rows: seq[string]
  var shownTabs: seq[SessionItem]
  var shownGroups: seq[SessionTabGroup]
  for g in vm.groups:
    if headers:
      groups.add g.planId
      folded.add $g.collapsed
      shownGroups.add g
    if not (g.collapsed and headers):
      for t in g.tabs:
        rows.add t.id
        shownTabs.add t
  var drawnFolded: seq[string]
  for e in view.all("folded"): drawnFolded.add e.attr("folded")
  # `data-ah-group` of the no-initiative node is "", which `all` skips: count
  # the headers by their fold fact instead, then compare the named ones.
  result.expect("tree nodes", drawnFolded, folded)
  var namedGroups: seq[string]
  for g in groups:
    if g.len > 0: namedGroups.add g
  result.expect("initiative nodes", view.values("group"), namedGroups)
  result.expect("rows", view.values("row"), rows)
  if not collapsed:
    result.expect("summary", view.values("summary"), @[vm.summaryText])
  for e in view.all("row"):
    if e.attr("active") == "true":
      result.expect("active row", e.attr("row"), vm.activeId.val)
  # CTF-P1d: each row's pie, its session's, on the fill drawn under it,
  # written out here: the active row on the selected-row ground
  # (`.ah-session-row-active`), every other on the list's panel; never the
  # old mark; a row off the rail keeps its status word.
  let p = ahPalette(mode)
  let drawnRows = view.all("row")
  for i in 0 ..< min(drawnRows.len, shownTabs.len):
    let tab = shownTabs[i]
    let at = "row " & tab.shortId
    var found: seq[string]
    if drawnRows[i].all("mark").len > 0: found.add at & " still draws a status mark"
    if not collapsed:
      found.expect("status word at " & at, drawnRows[i].values("status"), @[tab.statusLabel])
    found.add fillPieProblems(drawnRows[i], tab.pie,
                              if tab.active: p.activeRow else: p.panel, p, at)
    if found.len == 0:
      if collapsed and tab.active: inc listPies.railSelected
      elif collapsed: inc listPies.railPanel
      elif tab.active: inc listPies.rowSelected
      else: inc listPies.rowPanel
    result.add found
  # Each initiative's node: one pie, its group's, on the panel (or, for the
  # focused node, the tertiary fill GPUI draws under it); no `n/m` on its
  # line; its milestones in its tooltip. The node of no initiative draws
  # none.
  let nodes = view.all("folded")
  for i in 0 ..< min(nodes.len, shownGroups.len):
    let g = shownGroups[i]
    let at = "node " & g.title
    var found: seq[string]
    if nodes[i].all("mark").len > 0: found.add at & " still draws a status mark"
    if nodes[i].all("progress").len > 0: found.add at & " still prints its progress"
    for t in nodes[i].values("title"):
      if saysShare(t): found.add at & "'s title says a share: " & t
    if g.planId.len == 0:
      if nodes[i].all("pie").len > 0: found.add at & " (no initiative) draws a pie"
      result.add found
      continue
    found.expect("tooltip at " & at, nodes[i].attr("tooltip"),
                 g.title & " \xC2\xB7 " & g.pie.label)
    if nodes[i].all("group-pie").len != 1:
      found.add at & " draws " & $nodes[i].all("group-pie").len & " node pies"
    let fill = if g.planId == vm.focusedPlan.val: p.tertiary else: p.panel
    found.add fillPieProblems(nodes[i], g.pie, fill, p, at)
    if found.len == 0: inc listPies.nodes
    result.add found

proc checkInitiativeTabs(view: GpuiElement; vm: InitiativeTabStripVM; mode = dmDark): seq[string] =
  let tabs = vm.tabs
  let ready = vm.state.val == asReady
  result.expect("state", view.attr("state"),
                if ready and tabs.len == 0: "empty" else: stateName(vm.state.val))
  commonState(view, vm.state.val, vm.error.val, result)
  if not ready: return
  let layout = vm.singleLine
  var wanted: seq[string]
  for i in layout.visible:
    wanted.add(if tabs[i].kind == stkInitiative: initiativeKey(tabs[i].id)
               else: sessionKey(tabs[i].id))
  result.expect("tabs", view.values("tab"), wanted)
  var active = ""
  for e in view.all("tab"):
    if e.attr("active") == "true": active = e.attr("tab")
  result.expect("active tab", active, vm.activeTab.val)
  # Each drawn tab's pie, read from its initiative or session; the active
  # one's is the layout check's `bar-active-tab-pie`.
  let p = ahPalette(mode)
  for e in view.all("bar-tab"):
    for t in tabs:
      let key = if t.kind == stkInitiative: initiativeKey(t.id) else: sessionKey(t.id)
      if key == e.attr("bar-tab"):
        result.add tabPieProblems(e, t.pie, t.active, p, "bar tab " & t.title)
        let pies = e.all("bar-tab-pie")
        result.expect("bar-tab-pie of " & t.title, pies.mapIt(it.attr("bar-tab-pie")),
                      @[$t.active])
  result.expect("+N chip", view.values("overflow"),
                if layout.overflow.len > 0: @[$layout.overflow.len] else: @[])
  var barFailed, barWaiting = false
  for i in layout.overflow:
    let t = tabs[i]
    if t.kind == stkInitiative:
      barFailed = barFailed or t.state == isBlocked
      barWaiting = barWaiting or t.state == isNeedsInput
    else:
      barFailed = barFailed or t.session.attention == saFailed
      barWaiting = barWaiting or t.session.attention == saNeedsInput
  result.expect("+N chip's status", view.values("overflow-severity"),
                if layout.overflow.len > 0: @[severityOf(barFailed, barWaiting)] else: @[])
  if layout.overflow.len > 0:
    result.add chipPieProblems(view, hiddenBarTabs(tabs, layout.overflow),
                               vm.overflowOpen.val, p, "the bar's +N")
  # The `+N` menu: the hidden tabs, each with its pie, read from its
  # initiative or session, and its `n/m` only in its tooltip.
  var barMenu: seq[string]
  var wantedBarMenu: seq[string]
  if vm.overflowOpen.val:
    for i in layout.overflow:
      wantedBarMenu.add(if tabs[i].kind == stkInitiative: initiativeKey(tabs[i].id)
                        else: sessionKey(tabs[i].id))
  for m in view.all("menu"):
    if m.attr("menu") != "overflow": continue
    for item in m.all("menu-item"):
      barMenu.add item.attr("menu-item")
      for t in tabs:
        let key = if t.kind == stkInitiative: initiativeKey(t.id) else: sessionKey(t.id)
        if key == item.attr("menu-item"):
          if item.all("pie").len == 1: inc menuPies.bar
          result.add menuPieProblems(item, t.pie, t.active, p, "bar menu item " & t.title)
          result.expect("bar menu item's tooltip at " & t.title, item.attr("tooltip"),
                        t.tooltip)
  result.expect("+N menu", barMenu, wantedBarMenu)
  # The active initiative's recording switcher.
  var wantedNumbers: seq[string]
  var wantedHidden, wantedHiddenStatus: seq[string]
  for t in tabs:
    if t.active and t.kind == stkInitiative:
      let buttons = vm.recordingButtonsOf(t.id)
      for b in buttons.buttons: wantedNumbers.add $b.number
      if buttons.hidden > 0:
        wantedHidden.add $buttons.hidden
        # The hidden recordings are those whose numbers are not shown.
        var shown: seq[int]
        for b in buttons.buttons: shown.add b.number
        var failed, missing = false
        for e in vm.recordingButtonsOf(t.id, maxShown = high(int)).buttons:
          if e.number notin shown:
            failed = failed or e.state == rsFailed
            missing = missing or e.state == rsMissing
        wantedHiddenStatus.add severityOf(failed, missing)
  result.expect("recording buttons", view.values("recording"), wantedNumbers)
  result.expect("recordings behind +N", view.values("recordings-hidden"), wantedHidden)
  result.expect("recordings' +N status", view.values("recordings-hidden-severity"),
                wantedHiddenStatus)
  # The progress popup of the hovered initiative.
  let popupId = vm.popupId.val
  result.expect("popup", view.values("popup"), if popupId.len > 0: @[popupId] else: @[])
  if popupId.len > 0:
    let popup = vm.popupOf(popupId)
    let drawn = view.first("popup")
    if drawn != nil:
      result.expect("popup title", drawn.first("title").attr("title"), popup.title)
      result.expect("popup headline", drawn.values("headline"), @[popup.headline])
      var sessions: seq[string]
      for s in popup.sessions: sessions.add s.id
      result.expect("popup sessions", drawn.values("session"), sessions)
      # Its header's pie is the pie of the tab it hangs from (the popup
      # carries none of its own), and every pie in it is on the popup's
      # ground, written out here: the window's surface (`dropdown-surface()`,
      # `drawPopup`'s background).
      let fill = p.ground
      # Its only marks are its milestone legend's (the header's is its pie).
      var legendMarks = 0
      for legend in drawn.all("ms-legend"): legendMarks += legend.all("mark").len
      if drawn.all("mark").len > legendMarks:
        result.add "the popup still draws a status mark outside its milestone legend"
      var tabPie: seq[ProgressPie]
      for t in tabs:
        if t.kind == stkInitiative and t.id == popupId: tabPie.add t.pie
      let heads = drawn.all("popup-pie")
      if tabPie.len != 1 or heads.len != 1:
        result.add "the popup's header draws " & $heads.len & " pies for " & $tabPie.len &
                   " initiative tabs " & popupId
      else:
        let found = fillPieProblems(heads[0], tabPie[0], fill, p, "the popup's header")
        if found.len == 0: inc linePies.headers
        result.add found
      for line in drawn.all("session"):
        for s in popup.sessions:
          if s.id == line.attr("session"):
            let found = sessionLineProblems(line, s, fill, p, "popup line " & s.shortId)
            if found.len == 0 and line.all("pie").len == 1: inc linePies.popup
            result.add found
  # The sessions started elsewhere, and their menu.
  result.expect("elsewhere badge", view.values("elsewhere"),
                if vm.elsewhereCount > 0: @[$vm.elsewhereCount] else: @[])
  var elsewhereMenu: seq[string]
  for m in view.all("menu"):
    if m.attr("menu") == "elsewhere":
      elsewhereMenu = m.values("menu-item")
      # Each item's pie, read from its session (no item here is active).
      for item in m.all("menu-item"):
        for e in vm.elsewhere:
          if e.item.id == item.attr("menu-item"):
            if item.all("pie").len == 1: inc menuPies.elsewhere
            result.add menuPieProblems(item, e.item.pie, false, p,
                                       "elsewhere item " & e.item.shortId)
  var wantedElsewhere: seq[string]
  if vm.elsewhereOpen.val:
    for e in vm.elsewhere: wantedElsewhere.add e.item.id
  result.expect("elsewhere menu", elsewhereMenu, wantedElsewhere)
  # Previous / Next and auto-switch.
  let position = if vm.inboxPosition.len == 0: "inbox empty" else: vm.inboxPosition
  result.expect("inbox", view.values("inbox"), @[position])
  result.expect("auto-switch", view.values("auto-switch"), @[$vm.autoSwitch.val])

proc checkInitiatives(view: GpuiElement; vm: InitiativesVM; mode = dmDark): seq[string] =
  result.expect("state", view.attr("state"), stateName(vm.state.val))
  commonState(view, vm.state.val, vm.error.val, result)
  if vm.state.val != asReady: return
  let rows = vm.rows
  if rows.len == 0:
    result.expect("empty notice", view.values("notice"), @["empty"])
    return
  # A panel shorter than its rows draws the whole rows that fit, from the
  # first, and counts the rest on a `+N more` line (a GPUI window does not
  # scroll; issue
  # 2026-11-24-the-gpui-initiatives-panel-cuts-its-last-row-through-its-letters):
  # every initiative is drawn or counted, never both and never neither.
  let drawn = view.values("initiative").len
  let more = view.values("initiatives-more")
  if more.len > 0:
    result.expect("initiatives counted on the `+N more` line", more,
                  @[$(rows.len - drawn)])
    if drawn >= rows.len:
      result.add "a `+N more` line under all " & $rows.len & " initiatives"
  var ids, selected, folded: seq[string]
  for i, row in rows:
    if more.len > 0 and i >= drawn: break
    ids.add row.id
    selected.add $row.selected
    folded.add $row.folded
  result.expect("initiatives", view.values("initiative"), ids)
  result.expect("selection", view.values("selected"), selected)
  result.expect("folded", view.values("folded"), folded)
  result.expect("summary", view.values("summary"), @[vm.summaryText])
  let p = ahPalette(mode)
  for index, row in rows:
    for e in view.all("initiative"):
      if e.attr("initiative") == row.id:
        var wantedSessions: seq[string]
        if not row.folded:
          let shown = if row.expanded: row.sessions.len
                      else: min(row.sessions.len, 4)
          for i in 0 ..< shown: wantedSessions.add row.sessions[i].id
        result.expect("sessions of " & row.id, e.values("session"), wantedSessions)
        # Each session line's pie, on the fill drawn under the row, written
        # out here rather than read from the view's choice: the selected
        # initiative on the selected-row ground; every other row
        # (`.ah-initiative-row:nth-child(even)`) on the band,
        # `by-mode(secondary-hover, base-card)`; the rest on the panel.
        let fill = if row.selected: p.activeRow
                   elif index mod 2 == 1: (if mode == dmDark: p.hover else: p.menu)
                   else: p.panel
        for line in e.all("session"):
          for s in row.sessions:
            if s.id == line.attr("session"):
              let found = sessionLineProblems(line, s, fill, p,
                                              "line " & s.shortId & " of " & row.id)
              if found.len == 0 and line.all("pie").len == 1:
                if row.selected: inc linePies.selected
                elif index mod 2 == 1: inc linePies.band
                else: inc linePies.panel
              result.add found
        # The initiative's own line: one pie, its row's
        # (`InitiativeRow.pie`), on the same fill; no `n/m · p%` and no old
        # state mark on it (the row's only marks are its milestone legend's,
        # one per status it counts); its milestones in the row's tooltip.
        block:
          let at = "initiative " & row.id
          var found: seq[string]
          if e.all("progress").len > 0: found.add at & " still prints its progress"
          for t in e.values("title"):
            if saysShare(t): found.add at & "'s title says a share: " & t
          var legend = 0
          for status in MilestoneStatusClass:
            if row.statusCounts[status] > 0: inc legend
          if e.all("mark").len != legend:
            found.add at & " draws " & $e.all("mark").len & " marks, its legend " & $legend
          found.expect("tooltip at " & at, e.attr("tooltip"), initiativeTooltip(row))
          if row.pie.known and ($row.pie.done & " of " & $row.pie.total) notin e.attr("tooltip"):
            found.add at & "'s tooltip does not say its milestones"
          let own = e.all("initiative-pie")
          if own.len != 1:
            found.add at & " draws " & $own.len & " initiative pies, not one"
          else:
            found.add fillPieProblems(own[0], row.pie, fill, p, at)
          if found.len == 0:
            if row.selected: inc initiativePies.selected
            elif index mod 2 == 1: inc initiativePies.band
            else: inc initiativePies.panel
          result.add found
        # The selected initiative on the selected-row ground every list
        # shares, and no other row on it.
        let ground = e.attr("ground")
        if row.selected:
          result.expect("ground of the selected initiative " & row.id, ground,
                        ahPalette(mode).activeRow)
        elif ground == ahPalette(mode).activeRow:
          result.add "initiative " & row.id & " is not selected but is on the selected-row ground"

proc checkProgress(view: GpuiElement; vm: InitiativeProgressVM): seq[string] =
  let found = vm.state.val == asReady and vm.found
  result.expect("state", view.attr("state"),
                if vm.state.val == asReady and not vm.found: "empty"
                else: stateName(vm.state.val))
  commonState(view, vm.state.val, vm.error.val, result)
  if not found: return
  var groups, milestones, current: seq[string]
  for g in vm.groups:
    groups.add g.name
    for m in g.milestones:
      milestones.add m.id
      current.add $m.current
  result.expect("status groups", view.values("group"), groups)
  result.expect("milestones", view.values("milestone"), milestones)
  var drawnCurrent: seq[string]
  for e in view.all("milestone"): drawnCurrent.add e.attr("current")
  result.expect("current milestone", drawnCurrent, current)
  result.expect("headline", view.values("summary"), @[vm.headline])
  let summary = vm.current.executiveSummary
  result.expect("executive summary", view.values("executive-summary"),
                @[if summary.len > 0: summary else: "The plan states no executive summary."])

proc fleetInkProblems(view: GpuiElement; vm: FleetSnapshotVM; p: AhPalette): seq[string] =
  ## The inks the shared rules decide (the views tag each as `ink`, the
  ## colour they hand the text): an activity line red only on a row with no
  ## failure line (`activityLineIsError`), else the caption role, on the
  ## selected row as on any other; the active filter's count in the body
  ## role even at 0, another 0 in the disabled role.
  for row in vm.rows:
    for e in view.all("row"):
      if e.attr("row") != row.id: continue
      for i, a in e.all("activity"):
        let wanted = if activityLineIsError(row, i): p.textError else: p.rowDetail
        if a.attr("ink") != wanted:
          result.add "activity line " & $i & " of " & row.shortId &
                     (if row.failureText.len > 0: " (under a failure line)" else: "") &
                     " is drawn in " & a.attr("ink") & ", not " & wanted
  for e in view.all("filter"):
    let n = parseInt(e.attr("filter-count"))
    let wanted = if e.attr("active") == "true": p.textBody
                 elif n == 0: p.textDisabled else: p.textCaption
    let count = e.first("ink")
    if count.isNil or count.attr("ink") != wanted:
      result.add "the count of filter " & e.attr("filter") & " is drawn in " &
                 (if count.isNil: "nothing" else: count.attr("ink")) & ", not " & wanted

proc checkFleet(view: GpuiElement; vm: FleetSnapshotVM; mode = dmDark): seq[string] =
  result.expect("state", view.attr("state"), stateName(vm.state.val))
  commonState(view, vm.state.val, vm.error.val, result)
  if vm.state.val != asReady: return
  let counts = vm.counts
  var filters, filterCounts: seq[string]
  for f in FleetFilter:
    filters.add $f
    filterCounts.add $counts.filterCount(f)
  result.expect("filters", view.values("filter"), filters)
  result.expect("filter counts", view.values("filter-count"), filterCounts)
  for e in view.all("filter"):
    if e.attr("active") == "true":
      result.expect("active filter", e.attr("filter"), $vm.filter.val)
  let rows = vm.rows
  if rows.len == 0:
    result.expect("empty notice", view.values("notice"), @["empty"])
    return
  var ids, selected, expanded: seq[string]
  for row in rows:
    ids.add row.id
    selected.add $row.selected
    expanded.add $row.expanded
  result.expect("rows", view.values("row"), ids)
  result.expect("selection", view.values("selected"), selected)
  result.expect("unfolded", view.values("expanded"), expanded)
  for row in rows:
    for e in view.all("row"):
      if e.attr("row") == row.id:
        let shown = if row.expanded: row.activity.len else: min(1, row.activity.len)
        result.expect("activity of " & row.shortId, e.values("activity"), row.activity[0 ..< shown])
        result.expect("title of " & row.shortId, e.first("title").attr("title"), row.title)
        # The fleet's rows: the row's pie, on the panel, or on the
        # selected-row ground the selected row is drawn on; its status word
        # stays and says no count or share.
        let p = ahPalette(mode)
        let ground = if row.selected: p.activeRow else: p.panel
        result.add pieProblems(e, row.pie, ground, p, "row " & row.shortId)
        result.expect("ground of row " & row.shortId, e.attr("ground"), ground)
        let status = e.first("status").attr("status")
        if saysShare(status):
          result.add "the status of " & row.shortId & " says a share: " & status

const
  TextMinContrast = 4.5
    ## A line's words in the body, label, monospace and ended roles against
    ## the panel's ground (WCAG 2.2 SC 1.4.3,
    ## https://www.w3.org/TR/WCAG22/#contrast-minimum).
  StatusMinContrast = 3.0
    ## A status role's text (quiet, error, removed, warning, added, running):
    ## the design system's status colours, whose Light steps reach 3:1 and
    ## not 4.5:1 on the panel (WCAG 2.2 SC 1.4.11's floor for what tells a
    ## state apart, https://www.w3.org/TR/WCAG22/#non-text-contrast).
  TimelineFacts = ["line-kind", "level", "indent", "text", "role", "item-kind", "state",
                   "expanded", "focused", "count", "failed", "running", "path", "copy"]
    ## The facts a drawn timeline line carries (`lineFacts`), each compared
    ## with the viewmodel's line of the same id.

proc factsOf(line: TimelineLine): seq[(string, string)] =
  ## The viewmodel's line as the facts it should be drawn with, by the rule
  ## written out here rather than through `lineFacts`, so the check does not
  ## share the views' function.
  result = @[("line-kind", $line.kind), ("level", $line.level), ("indent", $line.indent),
             ("text", line.text), ("role", line.textRole)]
  if line.itemKind.len > 0: result.add ("item-kind", line.itemKind)
  if line.state != tisNone: result.add ("state", $line.state)
  if line.expandable: result.add ("expanded", $line.expanded)
  if line.focused: result.add ("focused", "true")
  if line.kind == tlkGroup:
    result.add ("count", $line.count)
    result.add ("failed", $line.failed)
    result.add ("running", $line.running)
  if line.path.len > 0: result.add ("path", line.path)
  if line.copyText.len > 0: result.add ("copy", line.copyText)

proc checkTimeline(view: GpuiElement; vm: SessionTimelineVM;
                   tail: SuggestedActionsVM = nil): seq[string] =
  ## The timeline's drawn lines against the viewmodel's: a run of its lines
  ## with no gap (the window the view shows), each with the viewmodel's
  ## facts; a group holding a running command names it on its line (never
  ## hidden); the chrome (status, connection badge, filter, the unseen chip,
  ## the running strip) as the viewmodel says.
  result.expect("load state", view.attr("state"),
                (case vm.state.val
                 of asIdle, asLoading: "loading"
                 of asError: "error"
                 of asReady: "ready"))
  result.expect("status", view.attr("session-status"), vm.statusLabel)
  result.expect("connection", view.attr("connection"), vm.connection.val)
  if vm.connection.val.len > 0:
    result.expect("badge", view.values("badge"), @[vm.connection.val])
  result.expect("filter", view.values("filter"),
                if vm.filter.val.len > 0: @[vm.filter.val] else: @[])
  case vm.state.val
  of asIdle, asLoading:
    result.expect("loading notice", view.values("notice"), @["loading"])
    return
  of asError:
    if vm.unresolvable.val.len > 0:
      result.expect("cannot-be-loaded notice", view.values("notice"), @["unresolvable"])
    else:
      commonState(view, vm.state.val, vm.error.val, result)
    return
  of asReady: discard
  if vm.isEmpty:
    result.expect("empty notice", view.values("notice"), @["empty"])
    return
  # A suggested-actions block's record lines follow the timeline's own.
  let lines = timelineLinesWith(vm.lines, tail)
  let drawn = view.all("line")
  if drawn.len == 0:
    result.add "no line is drawn of the " & $lines.len & " the viewmodel has"
    return
  var start = -1
  for i, line in lines:
    if line.id == drawn[0].attr("line"): start = i
  if start < 0:
    result.add "the first drawn line " & drawn[0].attr("line") & " is not the viewmodel's"
    return
  for k, e in drawn:
    if start + k >= lines.len:
      result.add "a line drawn past the viewmodel's last: " & e.attr("line")
      break
    let line = lines[start + k]
    if e.attr("line") != line.id:
      result.add "drawn line " & $k & " is " & e.attr("line") & ", the viewmodel's is " & line.id
      continue
    let wanted = factsOf(line)
    for fact in TimelineFacts:
      var want = ""
      for (k2, v) in wanted:
        if k2 == fact: want = v
      if e.attr(fact) != want:
        result.add line.id & "'s " & fact & ": drawn '" & e.attr(fact) &
                   "', the viewmodel says '" & want & "'"
    if line.kind == tlkGroup and line.running > 0:
      var named = false
      for part in e.all("part"):
        if part.attr("part") == "running" and part.drawnText.len > 0: named = true
      if not named: result.add "the group " & line.id & " holds a running command it does not name"
  # The chrome.
  let ids = drawn.mapIt(it.attr("line"))
  let runningId = runningLineId(lines, vm.runningLine)
  let strip = runningStripText(vm)
  let wantStrip = if strip.len > 0 and runningId notin ids: @[strip] else: @[]
  result.expect("running strip", view.values("running-strip"), wantStrip)
  result.expect("unseen chip", view.values("unseen"),
                if showsUnseenChip(vm): @[$vm.unseen.val] else: @[])

proc minContrastOf(role: string): float =
  if role in ["quiet", "error", "removed", "warning", "added", "running"]: StatusMinContrast
  else: TextMinContrast

proc timelineInkProblems(view: GpuiElement; p: AhPalette): seq[string] =
  ## Every drawn part of a line in its role's colour (`timelineInk`, the
  ## roles `agent_harbor_activity.styl` names), and every text at least
  ## its role's floor (`minContrastOf`) against the panel's ground in both
  ## modes.
  for e in view.all("part"):
    let role = e.attr("part")
    if e.attr("ink") != timelineInk(p, role):
      result.add "a " & role & " part is drawn in " & e.attr("ink") & ", not " &
                 timelineInk(p, role)
    elif contrastRatio(e.attr("ink"), p.panel) < minContrastOf(role):
      result.add "a " & role & " part (" & e.attr("ink") & ") is " &
                 formatFloat(contrastRatio(e.attr("ink"), p.panel), ffDecimal, 2) &
                 ":1 on the panel " & p.panel & ", under " & $minContrastOf(role) & ":1"

proc inkProblems(m: AhStoryMount; mode: DesignMode): seq[string] =
  ## The colours the shared rules decide, by surface: the fleet's
  ## (`fleetInkProblems`), and the inbox's Previous / Next in the disabled
  ## role while nothing waits.
  let p = ahPalette(mode)
  case m.surface
  of "agent-harbor-fleet":
    if m.fleet.state.val == asReady: result = fleetInkProblems(m.view, m.fleet, p)
  of "agent-harbor-session-activity", "agent-harbor-suggested-actions":
    result = timelineInkProblems(m.view, p)
  of "agent-harbor-inbox":
    result = inboxInkProblems(m.view, p)
  of "agent-harbor-initiative-tabs":
    # Previous / Next: the disabled role while nothing waits, the label role
    # while something does (what the browser computes). Each step is drawn
    # at full opacity: the colour alone says whether it can be pressed.
    let empty = m.initiativeTabs.inboxPosition.len == 0
    let wanted = if empty: p.textDisabled else: p.textLabel
    for e in m.view.all("step"):
      if e.attr("step") != (if empty: "disabled" else: "enabled"):
        result.add "the inbox step " & e.attr("button") & " is marked " & e.attr("step") &
                   " while the inbox is " & (if empty: "empty" else: "not empty")
      if e.attr("ink") != wanted:
        result.add "the inbox step " & e.attr("button") & " (" & e.attr("step") &
                   ") is drawn in " & e.attr("ink") & ", not " & wanted
      # The pointer over it: the hand only where it can be pressed, the
      # default arrow where it cannot (the browser's pointer stamp gives a
      # step in an empty inbox no hit kind). Spelled as the CSS names, not
      # through `cursorOf`, so the check does not share the view's rule.
      let cursor = if empty: "default" else: "pointer"
      if e.attr("cursor") != cursor:
        result.add "the inbox step " & e.attr("button") & " (" & e.attr("step") &
                   ") shows the " & e.attr("cursor") & " cursor, not " & cursor
    # Auto-switch on: its dot in the action border role in both modes
    # (`.ah-inbox-auto-on::before`: `colors-ui-border-action`).
    for e in m.view.all("auto-switch"):
      if e.attr("auto-switch") != "true": continue
      let dot = e.first("mark")
      if dot.isNil or dot.attr("mark") != p.borderAction:
        result.add "the auto-switch dot is " &
                   (if dot.isNil: "not drawn" else: "drawn in " & dot.attr("mark")) &
                   ", not in the action border colour " & p.borderAction
  else: discard

proc checkComposer(view: GpuiElement; vm: OmniboxComposerVM): seq[string] =
  ## The composer's drawn tree against its viewmodel (CTF-P2c): the phase
  ## and the route, the field, the header, the chips and their states, the
  ## destinations in their fixed order with the marked row, each state
  ## word, label and reason, the actions each offers, `Recent`, the form,
  ## and the send line. A body scrolled past a row (the sheet says how many
  ## sections it hid) may leave it out; the rows drawn keep their order.
  result.expect("phase", view.attr("phase"), $vm.phase)
  result.expect("route", view.attr("route"), $vm.route)
  result.expect("field", view.values("field"), @[ComposerPrefix & vm.fieldText])
  result.expect("header", view.values("header"), @[vm.headerText])
  if vm.isEmptyField:
    var recent: seq[string]
    for rec in vm.recent: recent.add rec.text
    result.expect("recent", view.values("recent-text"), recent)
    result.expect("destinations", view.values("dest").len, 0)
    # Nothing typed: no send line (the web draws none).
    result.expect("send", view.values("send").len, 0)
    return
  # A body that holds more than the sheet shows is scrolled (the web's
  # scrollport): the sections it scrolled past are not drawn, and the sheet
  # says how many it hid. Only then may a section be missing; what is
  # drawn is compared.
  let sheet = view.first("sheet")
  let scrolled = not sheet.isNil and
                 (sheet.attr("hidden-above") != "0" or sheet.attr("hidden-below") != "0")
  let drawnDests = view.values("dest")
  template section(what: string; drawn, wanted: untyped) =
    if not (scrolled and drawn.len == 0): result.expect(what, drawn, wanted)
  var chips, states: seq[string]
  for ch in vm.chips:
    chips.add ch.item.id
    states.add chipState(ch)
  section("chips", view.values("chip"), chips)
  section("chip states", view.values("chip-state"), states)
  let cites = vm.citesShown
  section("cites", view.values("cites"), if cites.len > 0: @[cites] else: @[])
  var dests, marked: seq[string]
  for row in vm.rows:
    if scrolled and $row.target notin drawnDests: continue
    dests.add $row.target
    marked.add $vm.rowMarked(row)
  result.expect("destinations", drawnDests, dests)
  result.expect("marked rows", view.values("marked"), marked)
  for row in vm.rows:
    for e in view.all("dest"):
      if e.attr("dest") != $row.target: continue
      result.expect("label of " & $row.target, e.values("label"), @[vm.rowLabel(row)])
      let word = stateWord(row)
      result.expect("state of " & $row.target, e.values("state"),
                    if word.len > 0: @[word] else: @[])
      let reason = vm.rowReason(row)
      result.expect("reason of " & $row.target, e.values("detail"),
                    if reason.len > 0: @[reason] else: @[])
      var actions: seq[string]
      if row.canStop: actions.add "stop"
      if row.canSendAgain: actions.add "send-again"
      if row.delivered and row.delivery == dsFailed: actions.add "retry"
      result.expect("actions of " & $row.target, e.values("action"), actions)
  section("form", view.values("form"), if vm.showsForm: @[$vm.intent] else: @[])
  if vm.showsSendLine and not vm.isEmptyField:
    result.expect("send", view.values("send"), @[vm.sendLabel])
    result.expect("send enabled", view.values("send-enabled"),
                  @[$(vm.canSend and vm.phase != cpSending)])
  else:
    result.expect("send", view.values("send").len, 0)

proc checkResults(view: GpuiElement; vm: ResultCommandsVM): seq[string] =
  ## The result commands' drawn tree against their viewmodel (CTF-P2c step
  ## 2): the query's kind, the field, the header, the line in place of the
  ## rows, every group in order with its state word, its rows in order with
  ## the one selected, and `+N more`. A body that holds more than the window
  ## leaves it ends early (the sheet says how many blocks it hid): what is
  ## drawn is then a prefix of the viewmodel's.
  result.expect("kind", view.attr("kind"), $vm.kind)
  result.expect("field", view.values("field"), @[vm.input])
  result.expect("header", view.values("header"), @[vm.headerText])
  let n = vm.notice
  result.expect("notice", view.values("notice-line"), if n.text.len > 0: @[n.text] else: @[])
  let sheet = view.first("sheet")
  let scrolled = not sheet.isNil and sheet.attr("hidden-below") != "0"
  var groups, states, rows, selected, more: seq[string]
  for g in vm.groups:
    groups.add g.group.id
    states.add stateWord(g.group)
    for i, r in g.rows:
      rows.add r.title
      selected.add $vm.isSelected(g, i)
    let m = moreLabel(g)
    if m.len > 0: more.add m
  template prefix(what: string; drawn, wanted: seq[string]) =
    if scrolled and drawn.len <= wanted.len: result.expect(what, drawn, wanted[0 ..< drawn.len])
    else: result.expect(what, drawn, wanted)
  prefix("groups", view.values("group"), groups)
  prefix("group states", view.values("state"), states)
  prefix("rows", view.values("row"), rows)
  prefix("selected rows", view.values("result-selected"), selected)
  prefix("more", view.values("more"), more)

proc checkSuggestion(view: GpuiElement; vm: SuggestedActionsVM): seq[string] =
  ## The suggested-actions block against its viewmodel (CTF-P2c step 3):
  ## drawn while the suggestion waits, with its phase, its label, its rows in
  ## order (checked and disabled as the viewmodel says), and both buttons;
  ## none once decided.
  let blocks = view.all("suggestion-phase")
  if not vm.shown:
    result.expect("block", blocks.len, 0)
    return
  if blocks.len != 1:
    result.add "the block is drawn " & $blocks.len & " times"
    return
  let b = blocks[0]
  result.expect("phase", b.attr("suggestion-phase"), $vm.phase)
  result.expect("approve label", b.attr("approve-label"), vm.approveLabel)
  result.expect("rows", b.values("suggested-action"), vm.rows.mapIt(it.id))
  result.expect("checked", b.values("action-checked"), vm.rows.mapIt($it.checked))
  result.expect("disabled", b.values("action-disabled"), vm.rows.mapIt($it.disabled))
  result.expect("buttons", b.values("suggested-button"), @["approve", "dismiss"])

proc checkControlCenter(view: GpuiElement; panels: seq[GpuiElement]; vm: ControlCenterVM;
                        mode = dmDark): seq[string] =
  ## The control center against its viewmodel (CTF-P2c step 4): its state,
  ## mode and the initiative a launch is for; the Initiatives panel it draws
  ## (the panel's own comparison, `checkInitiatives`, over the control
  ## center's `InitiativesVM`), or `No initiatives yet.` with an empty fleet;
  ## the waiting sessions in inbox order; the recent launches; the notice.
  result.expect("state", view.attr("cc-state"), $vm.state)
  result.expect("mode", view.attr("cc-mode"), $vm.mode)
  result.expect("launch for", view.attr("cc-launch-for"), vm.launchForTitle)
  result.expect("notice", view.attr("cc-notice"), vm.launchNotice.line)
  result.expect("recent", view.values("recent-launch"), vm.recent.mapIt(it.text))
  if vm.isEmptyFleet:
    result.expect("empty line", view.values("cc-empty-line"), @[NoInitiativesWords])
    result.expect("panel", panels.len, 0)
  else:
    if panels.len != 1:
      result.add "the Initiatives panel is drawn " & $panels.len & " times"
    else:
      result.add checkInitiatives(panels[0], vm.initiatives, mode)
  if vm.state != asReady:
    result.expect("waiting", view.values("waiting-session").len, 0)
    return
  # Whole rows only: the rows drawn are the first of the viewmodel's, in its
  # order, and a `+N more` line counts the rest (study D84).
  let drawn = view.values("waiting-session")
  let more = view.values("waiting-more")
  let ids = vm.waiting.mapIt(it.item.id)
  let shown = min(drawn.len, ids.len)
  result.expect("waiting", drawn, ids[0 ..< shown])
  result.expect("waiting words", view.values("waiting-words"),
                vm.waiting.mapIt(it.words)[0 ..< shown])
  result.expect("waiting counted", (if more.len == 1: parseInt(more[0]) else: 0),
                ids.len - shown)
  if shown == 0 and ids.len > 0: result.add "no waiting row is drawn"

proc checkGazeMark(view: GpuiElement; vm: GazeStatusVM): seq[string] =
  ## The status line's gaze mark against its viewmodel (CTF-P2c step 4):
  ## none when off; while tracking or paused, one mark with the state's words
  ## and the tooltip naming the pause key.
  result.expect("gaze", view.attr("gaze"), $vm.state.val)
  let marks = view.all("gaze-mark")
  if not vm.shown:
    result.expect("mark", marks.len, 0)
    return
  if marks.len != 1:
    result.add "the mark is drawn " & $marks.len & " times"
    return
  result.expect("mark state", marks[0].attr("gaze-mark"), $vm.state.val)
  result.expect("mark words", marks[0].attr("accessible-name"), vm.text)
  result.expect("tooltip", marks[0].attr("tooltip"), vm.tooltip)

proc checkPieStory(view: GpuiElement; fixture: string; mode: DesignMode): seq[string] =
  ## The progress pie's story against its data (`agent_harbor_pie_stories`):
  ## one band per ground in order, one row per role, one pie per column,
  ## each with its role, its share (`unknown` with no known progress) and
  ## its words; each drawn as a ring (or, unknown, the ring and a dot) in
  ## the palette's ink for its ground, which holds the pie's floor, measured
  ## here with GPUI's own contrast measure (`chrome.contrastRatio`) rather
  ## than the palette's; and a ring's wedge painted in that same ink with
  ## the ground as its rest, never a tint.
  let p = ahPalette(mode)
  let bands = pieStoryBands(fixture, mode)
  let drawnBands = view.all("pie-ground").filterIt(it.attr("pie") == "")
  result.expect("pie bands", drawnBands.mapIt(it.attr("pie-ground")),
                bands.mapIt($it.ground))
  for i, band in bands:
    if i >= drawnBands.len: break
    let b = drawnBands[i]
    let rows = b.all("pie-row")
    result.expect("rows of " & $band.ground, rows.mapIt(it.attr("pie-row")),
                  band.rows.mapIt($it.role))
    for j, row in band.rows:
      if j >= rows.len: break
      let pies = rows[j].all("pie")
      result.expect("pies of " & $band.ground & "/" & $row.role, pies.len, row.pies.len)
      for k, pie in row.pies:
        if k >= pies.len: break
        let e = pies[k]
        let at = $band.ground & "/" & $row.role & "/" & PieStoryColumns[k]
        result.expect("role at " & at, e.attr("pie"), $pie.role)
        result.expect("share at " & at, e.attr("pie-fraction"),
                      if pie.known: pie.pieStopPercent else: "unknown")
        result.expect("words at " & at, e.attr("pie-label"), pie.label)
        result.expect("accessible name at " & at, getAttribute(e, "aria-label"), pie.label)
        result.expect("shape at " & at, e.attr("pie-shape"), $pie.pieShapeOf)
        # No known progress: the ring and a dot, never the 0 % disc.
        var dots: seq[GpuiElement]
        collect(e, "data-ah-pie-dot", dots)
        result.expect("dot at " & at, dots.len, if pie.known: 0 else: 1)
        let inks = p.pieInks(pie.role, band.ground)
        result.expect("inks at " & at, (e.attr("pie-wedge"), e.attr("pie-edge"),
                      e.attr("pie-ground")),
                      (inks.wedge, inks.edge, p.pieGroundColour(band.ground)))
        let ground = e.attr("pie-ground")
        if contrastRatio(e.attr("pie-wedge"), ground) < PieInkFloor:
          result.add "the wedge at " & at & " is under " & $PieInkFloor & ":1 on its ground"
        # A ring's wedge is painted in the ring's ink over the ground alone.
        let painted = e.all("pie-disc")
        if pie.known:
          let want = "conic-gradient(" & e.attr("pie-edge") & " 0 " & pie.pieStopPercent &
            ", " & ground & " " & pie.pieStopPercent & " 100%)"
          result.expect("wedge paint at " & at, painted.mapIt(it.attr("pie-disc")), @[want])
        else:
          result.expect("wedge paint at " & at, painted.len, 0)

proc checkProcessSwitcher(view: GpuiElement; vm: ProcessSwitcherVM): seq[string] =
  ## The multi-process recording's tab against its viewmodel (CTF-P2c step
  ## 5): one active tab with the recording's name, its facts, and the
  ## recording switcher's buttons for the processes at the tab's slots --
  ## their numbers, tooltips and rings -- and `+N`.
  let tabs = view.all("tab").filterIt(it.attr("active") == "true")
  if tabs.len != 1:
    result.add "the recording's tab is drawn " & $tabs.len & " times"
    return
  let t = tabs[0]
  result.expect("title", t.attr("tab"), vm.title)
  result.expect("processes", t.attr("processes"), $vm.entries.val.len)
  result.expect("active", t.attr("process-active"), $vm.activeNumber)
  result.expect("ringed", t.attr("process-ringed"), $vm.ringedNumber)
  var slots = 0
  try: slots = parseInt(t.attr("process-slots"))
  except ValueError: result.add "no process-slots fact"
  let b = vm.buttons(slots)
  let drawn = t.all("recording")
  result.expect("buttons", drawn.mapIt(it.attr("recording")), b.buttons.mapIt($it.number))
  result.expect("tooltips", drawn.mapIt(it.attr("tooltip")), b.buttons.mapIt(it.tooltip))
  result.expect("rings", drawn.mapIt(it.attr("recording-ringed") == "true"),
                b.buttons.mapIt(it.ringed))
  result.expect("hidden", t.all("recordings-hidden").mapIt(it.attr("recordings-hidden")),
                (if b.hidden > 0: @[$b.hidden] else: newSeq[string]()))
  # The chip carries the ring when it hides the ringed process (study D80).
  result.expect("hidden ring",
                t.all("recordings-hidden").mapIt(it.attr("recordings-hidden-ringed") == "true"),
                (if b.hidden > 0: @[b.hiddenRinged] else: newSeq[bool]()))

type PlanBox = object
  ## One element of a render plan: where it is in the view (an absolutely
  ## placed element is its parent's position plus its own offset), its size,
  ## its parent's index (-1 for the root) and its `data-ah-*` facts.
  x, y, w, h, parent: int
  facts: JsonNode

proc planPx(n: JsonNode): int =
  ## "160px" -> 160; anything else (absent, a percentage) -> 0.
  let s = n.getStr
  if s.endsWith("px"): int(parseFloat(s[0 ..< ^2]) + 0.5) else: 0

proc planBoxes(n: JsonNode; ox, oy, parent: int; into: var seq[PlanBox]) =
  let st = n{"styles"}
  var (x, y) = (ox, oy)
  if st{"position"}.getStr == "absolute":
    x += planPx(st{"left"})
    y += planPx(st{"top"})
  let me = into.len
  into.add PlanBox(x: x, y: y, w: planPx(st{"w"}), h: planPx(st{"h"}), parent: parent,
                   facts: n{"attributes"})
  for c in n{"children"}.getElems: planBoxes(c, x, y, me, into)

proc fact(b: PlanBox; name: string): string =
  if b.facts.kind != JObject: "" else: b.facts{"data-ah-" & name}.getStr

proc checkSessionsBar(view: GpuiElement; frame: SessionsBarFrame;
                      mode = dmDark): seq[string] =
  ## A sessions bar frame against its story and viewmodel, read off the
  ## render plan: the setting and the shared fit (`frameFitOf`, for the room
  ## the frame gives its line and a row) on the root; the bands in their
  ## order and where they are, each extra row beyond its bar; the tabs the
  ## line and each row draw, in order, with their labels, attention and the
  ## active one, exactly the fit's; the `+N` chip where the fit puts it,
  ## after the tabs and inside its strip, holding the rest; and under
  ## `panel`, no tab in either bar and the docked list against the same
  ## viewmodel. The inbox group's width (the component's, for the story's
  ## inbox) is taken off the line's room before the fit; the group is drawn
  ## once, last on the line (in the docked list's head under `panel`), and
  ## no tab or chip reaches it.
  let story = frame.story
  let setting = story.setting
  let vm = frame.sessions
  result.expect("fixture", view.attr("sb-fixture"), story.fixture)
  result.expect("placement", view.attr("sb-placement"), $setting.placement)
  result.expect("overflow", view.attr("sb-overflow"), $setting.overflow)
  var boxes: seq[PlanBox]
  planBoxes(parseJson(GpuiRenderer().renderPlanJson(view)), 0, 0, -1, boxes)
  let (w, h) = (boxes[0].w, boxes[0].h)
  var bands: seq[string]
  var bandAt: Table[string, int]
  for i, b in boxes:
    let name = b.fact("sb-band")
    if name.len > 0:
      bands.add name
      bandAt[name] = i
  var wantGroup: GInboxGroup
  createRoot proc(dispose: proc()) =
    let s = inboxGroupStateOf(sessionsBarInboxOf(story.inbox, story.nexts, story.autoSwitch))
    wantGroup = GInboxGroup(shown: s.bellShown, badge: s.badge, prevEnabled: s.prevEnabled,
                            nextEnabled: s.nextEnabled, autoOn: s.autoSwitchOn)
    dispose()
  # The group whole on the line when the line holds it, the gap before it
  # and, where the tabs cannot wrap, a tab at its narrowest; otherwise none
  # (it gives way to the tabs; it is never cut).
  let full = inboxGroupWidthPx(wantGroup)
  let lineW = sessionsBarFrameGeometry(setting, 0, w, h).line.w
  let floor = if setting.overflow == sboPopup: vm.tabMinWidth else: 0
  let gw = if setting.placement == sbpPanel or lineW >= full + vm.tabGap + floor: full
           else: 0
  let groupRoom = if gw > 0 and setting.placement != sbpPanel: gw + vm.tabGap else: 0
  var groups: seq[int]
  for i, b in boxes:
    if b.fact("sb-group").len > 0: groups.add i
  result.expect("inbox groups", groups.len, if gw > 0: 1 else: 0)
  if setting.placement == sbpPanel:
    if groups.len == 1:
      result.expect("the inbox group's place", boxes[groups[0]].fact("sb-group"), "head")
    result.expect("bands", bands, @["body", "top-bar", "status-line"])
    result.expect("bar lines", view.all("sb-line").len, 0)
    result.expect("tabs", view.all("tab").len, 0)
    result.expect("docked lists", view.all("sb-dock").len, 1)
    let lists = view.all("surface").filterIt(it.attr("surface") == "agent-harbor-session-list")
    if lists.len != 1: result.add "the docked list is drawn " & $lists.len & " times"
    else: result.add checkSessionList(lists[0], vm, mode)
    return
  if vm.state.val != asReady:
    result.expect("mode", view.attr("sb-mode"), "none")
    return
  # The line's room does not depend on the rows; the bands do.
  let line0 = sessionsBarFrameGeometry(setting, 0, w, h)
  let fit = frameFitOf(vm, setting.overflow, line0.line.w - groupRoom, line0.rowWidth)
  let g = sessionsBarFrameGeometry(setting, fit.rows.len, w, h)
  result.expect("mode", view.attr("sb-mode"), $fit.mode)
  result.expect("rows", view.attr("sb-rows"), $fit.rows.len)
  result.expect("hidden", view.attr("sb-popup"), $fit.popup.len)
  result.expect("tab count", view.attr("sb-tabs"), $vm.tabs.len)
  if fit.rows.len > SessionsBarRowCap:
    result.add "the bar takes " & $fit.rows.len & " rows, over the window's " &
               $SessionsBarRowCap
  var wantedBands = @["body", "top-bar", "status-line"]
  let rowsName = if setting.placement == sbpTop: "top-rows" else: "bottom-rows"
  if fit.rows.len > 0: wantedBands.add rowsName
  result.expect("bands", bands, wantedBands)
  if bands != wantedBands: return
  let top = boxes[bandAt["top-bar"]]
  let status = boxes[bandAt["status-line"]]
  result.expect("top bar", (top.y, top.h), (g.topBar.y, g.topBar.h))
  result.expect("status line", (status.y, status.h), (g.statusLine.y, g.statusLine.h))
  var rowStrips: seq[int]
  if fit.rows.len > 0:
    let band = boxes[bandAt[rowsName]]
    if setting.placement == sbpTop:
      result.expect("top rows' start", band.y, 0)
      result.expect("top rows' end", band.y + band.h, top.y)
    else:
      result.expect("bottom rows' start", band.y, status.y + status.h)
      result.expect("bottom rows' end", band.y + band.h, h)
    for i, b in boxes:
      if b.fact("sb-row").len > 0: rowStrips.add i
  var lines: seq[int]
  for i, b in boxes:
    if b.fact("sb-line").len > 0: lines.add i
  if lines.len != 1:
    result.add "the bar's line is drawn " & $lines.len & " times"
    return
  let line = boxes[lines[0]]
  result.expect("line", (line.x, line.y, line.w), (g.line.x, g.line.y, g.line.w))
  if groups.len == 1:
    let gb = boxes[groups[0]]
    result.expect("the inbox group's place", gb.fact("sb-group"), "line")
    result.expect("the inbox group's strip", gb.parent, lines[0])
    result.expect("the inbox group's end", gb.x + gb.w, line.x + line.w)
    result.expect("the inbox group's width", gb.w, gw)
  # What each strip draws: its tabs, in order, with their words.
  let tabs = vm.tabs
  proc stripProblems(strip: int; wanted: seq[int]; at: string): seq[string] =
    var indexes, attention, wantedAttention: seq[string]
    var prevEnd = boxes[strip].x
    for b in boxes:
      if b.parent != strip or b.fact("sb-index").len == 0: continue
      indexes.add b.fact("sb-index")
      attention.add b.fact("attention")
      if b.x < prevEnd:
        result.add "tab " & b.fact("sb-index") & " " & at & " starts inside the one before it"
      prevEnd = b.x + b.w
    for i in wanted:
      wantedAttention.add $tabs[i].attention
    result.expect("tabs " & at, indexes, wanted.mapIt($it))
    result.expect("tab attention " & at, attention, wantedAttention)
    if prevEnd > boxes[strip].x + boxes[strip].w:
      result.add "the tabs " & at & " end at " & $prevEnd & ", past their strip"
  result.add stripProblems(lines[0], fit.inline, "on the line")
  result.expect("row count", rowStrips.len, fit.rows.len)
  for k, i in rowStrips:
    if k < fit.rows.len: result.add stripProblems(i, fit.rows[k], "on row " & $k)
  # The words and the active tab, off the elements.
  var labels, wantedLabels: seq[string]
  var active = ""
  for e in view.all("tab"):
    labels.add e.first("label").attr("label")
    if e.attr("active") == "true": active = e.attr("tab")
  for i in fit.inline: wantedLabels.add tabLabelOf(tabs[i])
  for r in fit.rows:
    for i in r: wantedLabels.add tabLabelOf(tabs[i])
  result.expect("tab labels", labels, wantedLabels)
  result.expect("active tab", active, vm.activeId.val)
  # The chip: on the line or the last row, after its tabs, holding the rest.
  var chips: seq[int]
  for i, b in boxes:
    if b.fact("sb-chip").len > 0: chips.add i
  result.expect("+N chip", chips.mapIt(boxes[it].fact("sb-chip")),
                if fit.chip: @[$fit.popup.len] else: @[])
  if fit.chip and chips.len == 1:
    let c = boxes[chips[0]]
    let strip = if fit.chipRow < 0: lines[0]
                elif fit.chipRow < rowStrips.len: rowStrips[fit.chipRow]
                else: -1
    if c.parent != strip:
      result.add "the +N chip is not on " &
                 (if fit.chipRow < 0: "the line" else: "row " & $fit.chipRow)
    else:
      var tabsEnd = boxes[strip].x
      for b in boxes:
        if b.parent == strip and b.fact("sb-index").len > 0: tabsEnd = max(tabsEnd, b.x + b.w)
      if c.x < tabsEnd:
        result.add "the +N chip starts at " & $c.x & ", inside the tabs ending at " & $tabsEnd
      let stripEnd = if fit.chipRow < 0: line.x + line.w - groupRoom
                     else: w - SessionsBarRowInsetPx
      if c.x + c.w > stripEnd:
        result.add "the +N chip ends at " & $(c.x + c.w) & ", past its strip's end " &
                   $stripEnd

proc checkStory(m: AhStoryMount; mode = dmDark): seq[string] =
  ## The drawn tree against the viewmodel the story built; empty when they
  ## agree.
  let view = m.view
  if view.attr("surface") != m.surface:
    return @["the view's root says surface '" & view.attr("surface") & "'"]
  case m.surface
  of "agent-harbor-session-tabs": checkSessionTabs(view, m.sessions, mode)
  of "agent-harbor-session-list": checkSessionList(view, m.sessions, mode)
  of "agent-harbor-initiative-tabs": checkInitiativeTabs(view, m.initiativeTabs, mode)
  of "agent-harbor-initiatives": checkInitiatives(view, m.initiatives, mode)
  of "agent-harbor-initiative-progress": checkProgress(view, m.progress)
  of "agent-harbor-fleet": checkFleet(view, m.fleet, mode)
  of "agent-harbor-composer": checkComposer(view, m.composer)
  of "agent-harbor-results": checkResults(view, m.results)
  of "agent-harbor-suggested-actions":
    checkTimeline(view, m.timeline, m.suggestion) & checkSuggestion(view, m.suggestion)
  of "agent-harbor-control-center":
    checkControlCenter(view, view.all("surface").filterIt(
      it.attr("surface") == "agent-harbor-initiatives"), m.center, mode)
  of "agent-harbor-status-gaze": checkGazeMark(view, m.gaze)
  of ProcessSwitcherSurface: checkProcessSwitcher(view, m.processes)
  of PieStorySurface: checkPieStory(view, m.fixture, mode)
  of SessionsBarFrameSurface: checkSessionsBar(view, m.sessionsBar, mode)
  of "agent-harbor-session-activity":
    if m.cardsFeed.isNil: checkTimeline(view, m.timeline)
    else:
      # The comparison story: the timeline half, and the cards half drawn
      # from the cards' viewmodel over the same events.
      var problems = checkTimeline(view, m.timeline)
      let painted = getAttribute(m.cardsFeed, "data-ct-agent")
      if painted != $m.cards.cards.agentFeed().len:
        problems.add "the cards half draws " & painted & " rows, the cards' feed has " &
                     $m.cards.cards.agentFeed().len
      problems & m.cards.againstCardsProblems(m.timeline, m.cards.timelineSource)
  of "agent-harbor-changes":
    checkChanges(view, m.changesInbox.changes, parseInt(view.attr("width-px")),
                 changesStoryContext(m.fixture))
  of "agent-harbor-inbox":
    checkInbox(view, m.changesInbox.inbox, parseInt(view.attr("width-px")),
               inboxStoryContext(m.fixture, StoryHostRequests()))
  of "agent-harbor-inbox-item":
    checkItemPage(view, m.changesInbox.inboxItem,
                  inboxItemStoryContext(m.fixture, StoryHostRequests()),
                  parseInt(view.attr("width-px")))
  else: @["this suite has no comparison for surface " & m.surface]

# ---------------------------------------------------------------------------
# The suites
# ---------------------------------------------------------------------------

proc agentHarborSection(): CodeTracerStorySection =
  for s in codeTracerStorySections():
    if s.title == AgentHarborSectionTitle: return s

let section = agentHarborSection()
let r = GpuiRenderer()

proc sizesOf(surface: string): seq[(string, int, int)] =
  ## The sizes a story of `surface` is rendered at.
  if surface == SessionsBarFrameSurface: @FrameSizes else: @Sizes

proc renderStory(story: CodeTracerStory; w, h: int; mode: DesignMode;
                 frame = true): tuple[problems: seq[string], mount: AhStoryMount] =
  ## Mounts the story, compares, tears it down. A story with no GPUI
  ## rendering is a problem, not an exception that ends the suite.
  gpui_reset_tree()
  let frameTitle = if frame and story.kind == "panel": frameTitleOf(story) else: ""
  try:
    let m = r.mountAgentHarborStoryGpui(story.surface, story.fixture, w, h, mode,
                                        frameTitle)
    result.mount = m
    result.problems = checkStory(m, mode) & drawnTextProblems(m.root) & inkProblems(m, mode) &
                      p3DrawnTextProblems(m.root)
    if not r.verifyRenderPlan(m.root):
      result.problems.add "the shadow tree builds no valid render plan"
    if frameTitle.len > 0 and m.root.first("frame-title").attr("frame-title") != frameTitle:
      result.problems.add "the panel's frame does not say " & frameTitle
    m.dispose()
  except ValueError as e:
    result.problems = @["no GPUI rendering: " & e.msg]

suite "CTF-P1b: the stories come from their one declaration":
  test "the Agent Harbor section is declared and holds the P2a stories":
    ck section.title == AgentHarborSectionTitle
    ck section.stories.len >= MinimumStories
    var changesInbox = 0
    for story in section.stories:
      if story.surface in ChangesInboxSurfaces: inc changesInbox
    ck changesInbox >= MinimumChangesInboxStories
    ck validateStorySections(@[section]).len == 0
    var ids: HashSet[string]
    for story in section.stories: ids.incl storybookId(section, story)
    ck ids.len == section.stories.len
    # The ids are StoryBook's: the reference captures are named after them.
    ck "codetracer-agent-harbor--initiative-tabs-popup" in ids
    ck "codetracer-agent-harbor--session-list-sidebar-tree-folded" in ids

proc coverProblems(pendingViews: openArray[PendingView]; surface = ""):
    tuple[missing, failures, stale: seq[string]; rendered, pending: int] =
  ## Every story of the section rendered at every size and mode: the
  ## stories with no GPUI rendering, the renderings that differ from their
  ## viewmodel, and the pending stories (`pendingViews`) that pass. A
  ## pending story is rendered too; only its failures are not counted
  ## against the views, and its passing everywhere is a failure of its own.
  ## `surface`, when given, renders that surface's stories only.
  for story in section.stories:
    if surface.len > 0 and story.surface != surface: continue
    let id = storybookId(section, story)
    let pending = pendingViews.isPending(story)
    if not pending and not hasGpuiRendering(story.surface):
      result.missing.add id & " (surface " & story.surface & ")"
    var passed = 0
    let sizes = sizesOf(story.surface)
    for (sizeName, w, h) in sizes:
      for mode in Modes:
        let (problems, _) = renderStory(story, w, h, mode)
        if problems.len == 0: inc passed
        elif not pending:
          result.failures.add id & " @ " & sizeName & "/" & $mode & ": " & problems.join("; ")
    if pending:
      inc result.pending
      if passed == sizes.len * Modes.len:
        result.stale.add stalePending(id, pendingViews.pendingStep(story))
    else:
      result.rendered += passed

suite "CTF-P1b: every Agent Harbor story has a GPUI rendering":
  test "test_ctf_p1b_gpui_views_cover_web_states":
    # The stories whose GPUI view a later step adds (`GpuiPendingViews`)
    # are rendered and reported, not counted; every other story as ever.
    ck unmatchedPending(GpuiPendingViews, section).len == 0
    let found = coverProblems(GpuiPendingViews)
    if found.missing.len > 0:
      echo "Stories with no GPUI rendering:\n  " & found.missing.join("\n  ")
    ck found.missing.len == 0
    if found.failures.len > 0:
      echo "GPUI renderings that differ from the viewmodel (" & $found.failures.len & "):\n  " &
        found.failures.join("\n  ")
    ck found.failures.len == 0
    if found.stale.len > 0: echo "  STALE ", found.stale.join("\n  STALE ")
    ck found.stale.len == 0
    var wanted = 0
    for story in section.stories:
      if not GpuiPendingViews.isPending(story):
        wanted += sizesOf(story.surface).len * Modes.len
    ck found.rendered == wanted
    # `+N` chips were compared with a pie and without one.
    echo "  +N chips compared: ", chipPies, " with a pie, ", chipsBare, " without"
    ck chipPies > 0 and chipsBare > 0
    # Every dropdown drew pies: a story set whose menus closed, or whose items
    # lost their pies, cannot pass by comparing none.
    echo "  menu item pies compared: ", menuPies.strip, " in the strip's +N menu, ",
         menuPies.bar, " in the bar's, ", menuPies.elsewhere, " in the elsewhere menu (",
         menuPies.active, " active)"
    ck menuPies.strip > 0 and menuPies.bar > 0 and menuPies.elsewhere > 0
    # Session lines drew pies on each row ground and in the popups, and the
    # popups' headers drew their tab's: a story set whose lines lost their
    # pies cannot pass by comparing none.
    echo "  session line pies compared: ", linePies.panel, " on the panel, ", linePies.band,
         " on the band, ", linePies.selected, " on the selected row, ", linePies.popup,
         " in a popup (", linePies.headers, " popup headers)"
    ck linePies.panel > 0 and linePies.band > 0 and linePies.selected > 0 and
       linePies.popup > 0 and linePies.headers > 0
    # The initiatives' own lines drew pies on each row ground.
    echo "  initiative line pies compared: ", initiativePies.panel, " on the panel, ",
         initiativePies.band, " on the band, ", initiativePies.selected, " on the selected row"
    ck initiativePies.panel > 0 and initiativePies.band > 0 and initiativePies.selected > 0
    # The session list drew pies on its rows on each ground, on the rail, and
    # on its initiative nodes.
    echo "  session list pies compared: ", listPies.rowPanel, " rows on the panel, ",
         listPies.rowSelected, " on the selected row, ", listPies.railPanel,
         " rail rows on the panel, ", listPies.railSelected, " on the selected row, ",
         listPies.nodes, " initiative nodes"
    ck listPies.rowPanel > 0 and listPies.rowSelected > 0 and listPies.railPanel > 0 and
       listPies.railSelected > 0 and listPies.nodes > 0
    echo "  rendered ", found.rendered, " story renderings (", section.stories.len - found.pending,
      " stories at their sizes × ", Modes.len, " modes); ", found.pending,
      " stories pending their GPUI view (", GpuiPendingViews.len, " entries)"

  test "a pending story that passes is reported as stale":
    # The list cannot outlive its view: a covered surface planted in it (the
    # progress pie's, which GPUI draws) passes, and each of its stories is
    # reported, saying to remove it from the list.
    let planted = @GpuiPendingViews & @[PendingView(surface: "agent-harbor-pie",
                                                     step: "a planted control")]
    let found = coverProblems(planted, "agent-harbor-pie")
    ck found.pending > 0
    ck found.stale.len == found.pending
    ck found.stale.allIt("remove it from the pending list" in it)

suite "CTF-P1b: the comparison can fail":
  # Positive controls: a drawn tree that disagrees with its viewmodel must be
  # reported, or a green run above would mean nothing.
  test "a tab activated after drawing is a mismatch until the view redraws":
    gpui_reset_tree()
    var story: CodeTracerStory
    for s in section.stories:
      if s.surface == "agent-harbor-session-tabs" and s.fixture == "multi-line": story = s
    ck story.surface.len > 0
    let host = r.createElement("div")
    let vm = createSessionTabsStoryVM(story.fixture)
    drawSessionTabStrip(r, host, vm, ahPalette(dmDark), 1440)
    ck checkSessionTabs(host, vm).len == 0
    let tabs = vm.tabs
    ck vm.activate(tabs[^1].id)
    let stale = checkSessionTabs(host, vm)
    ck stale.len > 0
    ck stale.join(" ").contains("active tab")
    drawSessionTabStrip(r, host, vm, ahPalette(dmDark), 1440)
    ck checkSessionTabs(host, vm).len == 0
    vm.dispose()

  test "the focused initiative's node draws its pie on the tertiary fill under it":
    # GPUI fills the focused initiative's node with the tertiary surface (the
    # web marks it by its title's ink), so its pie takes that fill's inks;
    # the comparison above holds every node's pie to its fill, and reports a
    # focused node drawn on the panel's inks.
    for mode in Modes:
      gpui_reset_tree()
      let p = ahPalette(mode)
      let host = r.createElement("div")
      let vm = createSessionListStoryVM("sidebar")
      var plan = ""
      for g in vm.groups:
        if g.planId.len > 0 and plan.len == 0: plan = g.planId
      vm.focusInitiative(plan)
      drawSessionList(r, host, vm, p, 360)
      ck checkSessionList(host, vm, mode).len == 0
      var focusedPie = ""
      for e in host.all("folded"):
        if e.attr("group") == plan:
          for d in e.all("pie"): focusedPie = d.attr("pie-ground")
      ck focusedPie == p.tertiary
      # Drawn for the other theme, the fills differ and the comparison says so.
      drawSessionList(r, host, vm, ahPalette(if mode == dmDark: dmLight else: dmDark), 360)
      ck checkSessionList(host, vm, mode).len > 0
      vm.dispose()

  test "a session list row under the pointer draws no other fill, and its pie holds the floor on it":
    # The web fills a hovered row with the hover surface and gives its pie
    # that fill's inks (`hoveredSessionRowPieGround`). GPUI draws no hover
    # state on a row: the pointer's `hover` reaches every row and changes
    # nothing the list draws, so the fill under a hovered row's pie is the
    # one it rests on (the panel, or the selected-row ground of the active
    # row), and its pie's ink, read after the hover, holds the 3.3:1 ink
    # floor (`PieInkFloor`) on that fill. A host that gains a hover fill
    # fails here until its pie takes that fill's inks.
    var hovered = 0
    for mode in Modes:
      let p = ahPalette(mode)
      var least = Inf
      var held = true
      for fixture in ["sidebar", "sidebar-collapsed", "docked"]:
        gpui_reset_tree()
        let host = r.createElement("div")
        let vm = createSessionListStoryVM(fixture)
        drawSessionList(r, host, vm, p, if fixture == "docked": 1440 else: 360)
        let before = $snapshotTree(host)
        for row in host.all("row"): fireEvent(row, "hover")
        ck $snapshotTree(host) == before
        for row in host.all("row"):
          let fill = if row.attr("active") == "true": p.activeRow else: p.panel
          for d in row.all("pie"):
            let ratio = contrastRatio(d.attr("pie-wedge"), fill)
            least = min(least, ratio)
            if d.attr("pie-ground") != fill or ratio < PieInkFloor:
              held = false
              echo "  ", mode, " ", fixture, " row ", row.attr("row"), ": ",
                   d.attr("pie-wedge"), " on ", fill, " ", formatFloat(ratio, ffDecimal, 2), ":1"
            inc hovered
        vm.dispose()
      echo "  ", mode, ": hovered rows' pies on the fill drawn under them, least ",
           formatFloat(least, ffDecimal, 2), ":1"
      ck held
    ck hovered > 0

  test "an initiative row under the pointer draws no other fill, and its pies hold the floor on it":
    # The web fills a hovered initiative row with the hover surface and
    # gives its pies that fill's inks (`hoveredInitiativeRowPieGround`).
    # GPUI draws no hover state on a row: the pointer's `hover` reaches
    # every row and changes nothing the panel draws, so the fill under a
    # hovered row's pies (its own and its session lines') is the one it
    # rests on, its `ground` fact, and each pie's ink, read after the hover,
    # holds the 3.3:1 ink floor (`PieInkFloor`) on it. A host that gains a
    # hover fill fails here until its pies take that fill's inks.
    var hovered = 0
    for mode in Modes:
      let p = ahPalette(mode)
      var least = Inf
      var held = true
      for fixture in ["populated", "selected"]:
        gpui_reset_tree()
        let host = r.createElement("div")
        let vm = createInitiativesStoryVM(fixture)
        drawInitiativesPanel(r, host, vm, p, 1440)
        let before = $snapshotTree(host)
        for row in host.all("initiative"): fireEvent(row, "hover")
        ck $snapshotTree(host) == before
        for row in host.all("initiative"):
          let fill = row.attr("ground")
          for d in row.all("pie"):
            let ratio = contrastRatio(d.attr("pie-wedge"), fill)
            least = min(least, ratio)
            if d.attr("pie-ground") != fill or ratio < PieInkFloor:
              held = false
              echo "  ", mode, " ", fixture, " initiative ", row.attr("initiative"), ": ",
                   d.attr("pie-wedge"), " on ", fill, " ", formatFloat(ratio, ffDecimal, 2), ":1"
            inc hovered
        vm.dispose()
      echo "  ", mode, ": hovered initiative rows' pies on the fill drawn under them, least ",
           formatFloat(least, ffDecimal, 2), ":1"
      ck held
    ck hovered > 0

  test "the drawn tree follows the viewmodel through its own render effect":
    var story: CodeTracerStory
    for s in section.stories:
      if s.surface == "agent-harbor-initiatives" and s.fixture == "populated": story = s
    gpui_reset_tree()
    let m = r.mountAgentHarborStoryGpui(story.surface, story.fixture, 760, 640)
    ck checkStory(m).len == 0
    let first = m.initiatives.rows[0].id
    m.initiatives.select(first)
    ck checkStory(m).len == 0
    ck m.view.first("selected").attr("selected") in ["true", "false"]
    var selectedDrawn = ""
    for e in m.view.all("initiative"):
      if e.attr("selected") == "true": selectedDrawn = e.attr("initiative")
    ck selectedDrawn == first
    m.dispose()

  test "a timeline line opened after drawing is reported until the view redraws":
    # The session activity timeline: a group opened in the viewmodel with no
    # redraw is drawn closed, and the check says so; the view's own render
    # effect then redraws it, and the two agree again.
    gpui_reset_tree()
    let host = r.createElement("div")
    let vm = createSessionActivityStoryVM("populated")
    drawSessionActivity(r, host, vm, ahPalette(dmDark), 760, 600)
    ck checkTimeline(host, vm).len == 0
    var group = ""
    for line in vm.lines:
      if line.kind == tlkGroup and group.len == 0: group = line.id
    ck group.len > 0
    vm.toggle(group)
    let stale = checkTimeline(host, vm)
    ck stale.len > 0
    ck stale.join(" ").contains(group & "'s expanded")
    drawSessionActivity(r, host, vm, ahPalette(dmDark), 760, 600)
    ck checkTimeline(host, vm).len == 0
    # A group line whose count is drawn other than the viewmodel's is
    # reported too.
    for e in host.all("line"):
      if e.attr("line") == group: r.setAttribute(e, "data-ah-count", "99")
    ck checkTimeline(host, vm).join(" ").contains(group & "'s count")
    vm.dispose()

  test "a fact that names a word the view does not draw is a mismatch":
    # The text checks compare `data-ah-*` facts with the viewmodel; this holds
    # the facts to the drawing. Redraw one tab's title under its fact and the
    # suite must say so.
    var story: CodeTracerStory
    for s in section.stories:
      if s.surface == "agent-harbor-session-tabs" and s.fixture == "single-line": story = s
    gpui_reset_tree()
    let m = r.mountAgentHarborStoryGpui(story.surface, story.fixture, 1440, 900)
    ck drawnTextProblems(m.root).len == 0
    let label = m.view.first("label")
    ck label != nil and childCount(label) == 1
    r.setTextContent(nthChild(label, 0), "not the viewmodel's title")
    let problems = drawnTextProblems(m.root)
    ck problems.len == 1
    ck problems.join(" ").contains("draws 'not the viewmodel's title'")
    m.dispose()

  test "a sessions bar frame that is not the fit's is reported":
    # The frame draws itself again when its sessions move, so a tab
    # activated agrees at once; facts planted on the drawn tree -- a tab
    # that is not the fit's on the line, a row count the fit does not make,
    # a chip that holds another count -- are each reported.
    var story: CodeTracerStory
    for s in section.stories:
      if s.surface == SessionsBarFrameSurface and s.fixture == "bottom-popup": story = s
    ck story.surface.len > 0
    gpui_reset_tree()
    let m = r.mountAgentHarborStoryGpui(story.surface, story.fixture, 1440, 900)
    ck checkStory(m).len == 0
    let vm = m.sessionsBar.sessions
    ck vm.activate(vm.tabs[0].id)
    ck checkStory(m).len == 0
    let tab = m.view.first("sb-index")
    r.setAttribute(tab, "data-ah-sb-index", "39")
    ck checkStory(m).join(" ").contains("tabs on the line")
    r.setAttribute(m.view, "data-ah-sb-rows", "2")
    ck checkStory(m).join(" ").contains("rows: drawn 2")
    let chip = m.view.first("sb-chip")
    r.setAttribute(chip, "data-ah-sb-chip", "1")
    ck checkStory(m).join(" ").contains("+N chip")
    m.dispose()

  test "the two colour modes draw the design system's two palettes":
    var story: CodeTracerStory
    for s in section.stories:
      if s.surface == "agent-harbor-session-tabs" and s.fixture == "single-line": story = s
    for mode in Modes:
      gpui_reset_tree()
      let m = r.mountAgentHarborStoryGpui(story.surface, story.fixture, 1440, 900, mode)
      let tab = m.view.first("tab")
      # The first tab's pie, in the mode's ink for the tab's ground.
      let item = m.sessions.tabs[0]
      let p = ahPalette(mode)
      ck tab.first("pie").attr("pie-wedge") ==
        p.pieInks(item.pie.role, p.pieGroundColour(tabPieGround(item.active))).wedge
      m.dispose()
    ck ahPalette(dmDark).panel != ahPalette(dmLight).panel

proc fixtureSnapshot(): FleetSnapshot =
  var got: ref FleetSnapshot
  newFixtureDataSource().loadFleet proc(answer: DataResult[FleetSnapshot]) =
    doAssert answer.ok, answer.error
    got = new FleetSnapshot
    got[] = answer.value
  doAssert not got.isNil, "the fixture source answers synchronously"
  got[]

suite "CTF-P1b: the fleet's and the inbox's inks follow the shared rules":
  test "an error-level activity line: red without a failure line, caption under one":
    # The story data holds error-level activity only under failure lines, so
    # the other case is made from it: one failed session of the embedded
    # synthetic fleet given the running status, served through the
    # production `SnapshotDataSource` seam.
    # A failed row shows its reason once, as its failure line, so the line
    # the reason was read from is no activity line under it (the fleet
    # viewmodel leaves it out); an error-level line under a failure line is
    # an OLDER, different error. Every other failed session is given one,
    # oldest in its history, so that case is on screen too.
    var snapshot = fixtureSnapshot()
    var id = ""
    for s in snapshot.sessions.mitems:
      if id.len == 0 and s.status == fsFailed:
        for a in s.recent:
          if a.level == "error": id = s.id
        if id.len > 0:
          s.status = fsRunning
          s.rawStatus = "running"
      elif s.status == fsFailed:
        s.recent.insert(FleetActivity(kind: fakLog, level: "error",
                                      text: "error: an earlier attempt failed"), 0)
    ck id.len > 0
    for mode in Modes:
      gpui_reset_tree()
      let p = ahPalette(mode)
      let vm = newFleetSnapshotVM(newSnapshotDataSource(snapshot))
      vm.load()
      let host = r.createElement("div")
      r.drawFleetPanel(host, vm, p, 1440)
      ck fleetInkProblems(host, vm, p).len == 0
      var red, quiet: GpuiElement
      for row in vm.rows:
        for e in host.all("row"):
          if e.attr("row") != row.id: continue
          for i, a in e.all("activity"):
            if row.activityLevels[i] != "error": continue
            if row.failureText.len == 0 and red.isNil: red = a
            elif row.failureText.len > 0 and quiet.isNil: quiet = a
      ck not red.isNil and not quiet.isNil
      ck red.attr("ink") == p.textError
      ck quiet.attr("ink") == p.rowDetail
      # Negative control: the two inks swapped are both reported.
      r.tag(red, "ink", p.rowDetail)
      r.tag(quiet, "ink", p.textError)
      let problems = fleetInkProblems(host, vm, p).join(" ")
      ck problems.contains("of " & id[0 ..< 8] & " is drawn in " & p.rowDetail)
      ck problems.contains("(under a failure line) is drawn in " & p.textError)
      vm.dispose()

  test "a pressable arrow with nothing waiting, and the active 0 quiet, are reported":
    for (surface, fixture) in [("agent-harbor-initiative-tabs", "empty"),
                               ("agent-harbor-fleet", "empty")]:
      gpui_reset_tree()
      let m = r.mountAgentHarborStoryGpui(surface, fixture, 1440, 900, dmLight)
      ck inkProblems(m, dmLight).len == 0
      let p = ahPalette(dmLight)
      if surface == "agent-harbor-fleet":
        for f in m.view.all("filter"):
          if f.attr("active") == "true": r.tag(f.first("ink"), "ink", p.textDisabled)
        ck inkProblems(m, dmLight).join(" ").contains("the count of filter")
      else:
        r.tag(m.view.first("step"), "ink", p.textLabel)
        ck inkProblems(m, dmLight).join(" ").contains("the inbox step")
      m.dispose()

  test "an arrow drawn disabled while a session waits is reported":
    for mode in [dmDark, dmLight]:
      gpui_reset_tree()
      let m = r.mountAgentHarborStoryGpui("agent-harbor-initiative-tabs", "next",
                                          1440, 900, mode)
      ck inkProblems(m, mode).len == 0
      let step = m.view.first("step")
      ck step.attr("step") == "enabled"
      r.tag(step, "ink", ahPalette(mode).textDisabled)
      ck inkProblems(m, mode).join(" ").contains("the inbox step")
      m.dispose()

  test "a disabled arrow under the pressable cursor is reported":
    for mode in [dmDark, dmLight]:
      gpui_reset_tree()
      let m = r.mountAgentHarborStoryGpui("agent-harbor-initiative-tabs", "empty",
                                          1440, 900, mode)
      ck inkProblems(m, mode).len == 0
      let step = m.view.first("step")
      ck step.attr("step") == "disabled"
      r.tag(step, "cursor", "pointer")
      ck inkProblems(m, mode).join(" ").contains("shows the pointer cursor")
      m.dispose()

  test "the auto-switch dot in the action surface's colour is reported":
    # Light only: in Dark the action surface and the action border are one
    # colour (#6366f1), which is why the defect showed only in Light.
    for mode in [dmLight]:
      gpui_reset_tree()
      let m = r.mountAgentHarborStoryGpui("agent-harbor-initiative-tabs", "auto-switch",
                                          1440, 900, mode)
      ck inkProblems(m, mode).len == 0
      let toggle = m.view.first("auto-switch")
      ck toggle.attr("auto-switch") == "true"
      r.tag(toggle.first("mark"), "mark", ahPalette(mode).action)
      ck inkProblems(m, mode).join(" ").contains("the auto-switch dot is drawn in " &
                                                 ahPalette(mode).action)
      m.dispose()

suite "CTF-P1c D7: a tree node's counts keep their floor":
  test "the counts never go below their floor, and the title gives way first":
    # The limits `drawGroupHeader` hands GPUI's flex layout. At a laptop's
    # and a sidebar's width the title keeps half the line; on a node 120px
    # wide (the node's `n/m` gone to its pie's words, a 200px node still
    # leaves the title half) the title's least drops below half, and the
    # counts' least stays their floor, `1…`, a pixel over its words.
    const counts = "1 needs input \xC2\xB7 2 running"
    let floorPx = int(ceil(textWidth(countsFloor(counts), CaptionPx))) + 1
    for widthPx in [1440, 360]:
      let w = groupHeaderWidths(widthPx, counts, pied = true)
      ck w.titleMin == (widthPx - 2 * InsetPx) div 2
      ck w.countsMin == floorPx
    let narrow = groupHeaderWidths(120, counts, pied = true)
    ck narrow.countsMin == floorPx
    ck narrow.titleMin < (120 - 2 * InsetPx) div 2
    ck narrow.titleMin + narrow.countsMin + 12 + PieLinePx + 3 * 8 <= 120 - 2 * InsetPx

suite "CTF-P1b: the GPUI views share the viewmodels, not the web views":
  test "no GPUI Agent Harbor view imports a web view or the web renderer":
    # The words both front-ends say live in `viewmodel/views/agent_harbor_words`,
    # which renders nothing. A GPUI view that imported an `isonim_*_view`
    # module, the IsoNim DSL or the web renderer to reach a helper would put
    # the web's rendering code in the native front-end's closure.
    const viewDir = currentSourcePath().parentDir.parentDir / "agent_harbor"
    var scanned = 0
    var offenders: seq[string]
    for path in walkFiles(viewDir / "*.nim"):
      inc scanned
      for line in readFile(path).splitLines:
        let code = line.strip
        if not (code.startsWith("import ") or code.startsWith("from ")): continue
        for forbidden in ["views/isonim_", "isonim/dsl", "isonim/web"]:
          if forbidden in code: offenders.add path.extractFilename & ": " & code
    ck scanned >= 6
    if offenders.len > 0: echo "  web imports:\n    " & offenders.join("\n    ")
    ck offenders.len == 0

suite "CTF-P1b: the initiative bar's tabs are the shared tab gap apart":
  # The web's initiative tabs are session tabs (`.session-tab`), so they sit
  # the tab's own margin apart (`CONTROL_GAP`, 6px), the gap the shared
  # tab fit counts (`tab_layout.TabGapPx`). GPUI's bar lays its tabs out in
  # a flex line whose `gap` is that space; a gap of its own would place
  # every tab after the first off the web's.
  test "the GPUI bar's line spaces its tabs by the shared tab_layout.TabGapPx":
    for fixture in ["overflow-40", "next"]:
      gpui_reset_tree()
      let m = r.mountAgentHarborStoryGpui("agent-harbor-initiative-tabs", fixture,
                                          1440, 900, dmDark)
      let tabs = m.view.all("bar-tab")
      ck tabs.len >= 2
      let line = parseJson(r.renderPlanJson(r.parentNode(tabs[0])))
      let gap = line{"styles"}{"gap"}.getStr
      if gap != $tab_layout.TabGapPx & "px":
        echo "  the initiative bar's tabs (", fixture, ") are ", gap,
             " apart; the shared tab gap is ", tab_layout.TabGapPx, "px"
      ck gap == $tab_layout.TabGapPx & "px"
      m.dispose()

suite "CTF-P1b: the +N chip is the web's":
  # The web's `+N` chip (`.session-tab-overflow.ah-tab-overflow-count`)
  # draws its `::before` before the count, the design's 18px chevron-down
  # (`build_chevron_down.svg`, 1.125rem), when what it hides asks nothing of
  # the reader; when it hides a waiting or a failed tab, the most severe
  # one's pie in the chevron's place (`.ah-chip-pie`), 0.25rem from the
  # count. The chip's width is its padding, that glyph and its words.
  # Each session strip and initiative bar story at the laptop size is held
  # to the committed web record's chip (`strip-overflow`, `bar-overflow`).
  test "each strip's +N chip draws the web's glyph at the web's width":
    const repoDir = currentSourcePath().parentDir.parentDir.parentDir.parentDir.parentDir
    let record = parseJson(readFile(repoDir / "src" / "tests" / "visual" /
                                    "agent-harbor-web-regions.json"))["captures"]
    var problems: seq[string]
    var compared = 0
    for story in section.stories:
      if story.surface notin ["agent-harbor-initiative-tabs", "agent-harbor-session-tabs"]:
        continue
      let sid = storybookId(section, story)
      let id = "agent-harbor-" & sid["codetracer-agent-harbor--".len .. ^1] & "-laptop-dark"
      let region = if story.surface == "agent-harbor-initiative-tabs": "bar-overflow"
                   else: "strip-overflow"
      let web = record{id}{"regions"}{region}
      if web.isNil: continue
      gpui_reset_tree()
      let m = r.mountAgentHarborStoryGpui(story.surface, story.fixture, 1440, 900, dmDark)
      let chip = m.view.first("overflow")
      if chip.isNil:
        problems.add id & ": GPUI draws no +N chip; the web's is " & $web["w"].getFloat & "px"
        m.dispose()
        continue
      inc compared
      let severity = parseEnum[HiddenSeverity](chip.attr("overflow-severity"))
      let h = HiddenSummary(hidden: parseInt(chip.attr("overflow")), severity: severity)
      let w = overflowChipExactWidth(h)
      if abs(w - web["w"].getFloat) > 2.0:
        problems.add id & ": the +N chip is " & formatFloat(w, ffDecimal, 1) &
                     "px wide in GPUI, " & formatFloat(web["w"].getFloat, ffDecimal, 1) &
                     "px on the web"
      let glyph = chip.first("chevron")
      let pies = chip.all("pie").len
      if severity == hsNone:
        if glyph.isNil or glyph.attr("chevron") != "chevron" or pies > 0:
          problems.add id & ": the +N chip draws " &
                       (if glyph.isNil: "no chevron" else: "a " & glyph.attr("chevron") & " chevron") &
                       " and " & $pies & " pies, the web's the chevron alone"
      elif not glyph.isNil or pies != 1:
        problems.add id & ": the +N chip draws " &
                     (if glyph.isNil: "no chevron" else: "a " & glyph.attr("chevron") & " chevron") &
                     " and " & $pies & " pies, the web's one pie in the chevron's place"
      m.dispose()
    for p in problems: echo "  CHIP ", p
    ck compared >= 4
    ck problems.len == 0

whenEveryTestRan "every assertion ran":
  check countedAssertions == 119  # 114, then 5 for the pending views (CTF-P4 step 3c)
