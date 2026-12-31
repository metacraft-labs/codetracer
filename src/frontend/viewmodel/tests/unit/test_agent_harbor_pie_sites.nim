## The web's progress pies at their sites (CTF-P1d step 5b): every story of
## a family whose rows, lines or tabs draw a pie, mounted through the
## production web views on the mock DOM, against the viewmodel each story
## builds (`stories/agent_harbor_stories`, the constructors StoryBook and the
## GPUI and terminal hosts share).
##
## For each site that draws a pie:
##   * exactly one pie (`span.ah-pie`);
##   * its role (`data-ah-pie-role`), its share (`data-ah-pie-p`, or the
##     `ah-pie-unknown` shape when no progress is known) and its accessible
##     name (`aria-label`) are the viewmodel's `pie` -- so a view that
##     recomputes a pie, or draws another item's, differs;
##   * it is drawn on the ground the site sits on (`ah-pie-on-<ground>`);
##   * the site's own words print no count or share (`3/19`, `16%`): the pie
##     says it now.
##
## The sites so far: the fleet's rows (on the panel, the selected one on
## the selected-row ground every list shares), the tabs of the session strip
## and of the initiative bar (each tab's pie on its own ground; an
## initiative's `n/m` only in its tooltip), and both strips' `+N` chips:
## the pie of the most severe tab the chip hides (`chipPie`), the unknown
## shape with no wedge, named by the chip's own words (`chipTitle`), on
## the ground of the fill under the chip (the strip's at rest, the
## generated per-theme `ah-pie-on-open-chip` while open), beside the
## count; no pie when nothing hidden waits or failed, and no old mark
## (`ah-tab-mark`); and the items of the dropdowns (the strips' `+N` menus,
## the sessions-elsewhere menu): one pie each, the item's session's or
## initiative's, on the menu's ground (the window's surface) or, for the
## active item, the active tab's; no old mark, and no `n/m` or `%` among
## an item's words (an initiative's `n/m` is in its tooltip); the bar's
## `+N` menu item marked `active` exactly where its tab is; and the session
## lines of the Initiatives panel (on its own and inside the control
## center) and of an initiative's popup: one pie each, the session's, on
## the fill drawn under the line (the row's: the panel, the band of every
## other row, or the selected row; the popup's: the window's surface), the
## status word still drawn, no old mark; the popup's header one pie, its
## initiative tab's (`StripTab.pie`), on the popup's ground; each initiative's
## line of the Initiatives panel one pie, its row's (`InitiativeRow.pie`),
## after its fold control, on its row's ground, no old mark, no `n/m · p%`
## on the line and its tooltip saying its milestones; under the pointer a
## row's pies take the hover fill's inks, and so does an inactive tab's own
## pie, an initiative tab's too, while the popup the pointer opens inside
## that tab keeps the window's inks; and the session
## list (the sidebar, the docked panel and the collapsed rail): each row one
## pie, its session's, on the fill drawn under it (the panel, or the
## selected-row ground for the active row; under the pointer, the hover
## fill, whose inks the generated sheet gives a hovered row's pie), no old
## mark; each initiative's
## node one pie, its group's (`SessionTabGroup.pie`), on the panel, its
## line printing no `n/m` or `%` and its tooltip saying its milestones;
## the node of the sessions launched for no initiative no pie. The GPUI and
## terminal hosts hold the same rules in their cover tests
## (`test_ctf_p1b_gpui_views_cover_web_states`,
## `test_ctf_p1b_tui_views_cover_web_states`).
##
## No mocks of the subject: the viewmodels read the committed synthetic
## fixture set; the mock renderer is the one both `vm-unit` lanes drive.

import std/[math, options, sequtils, strutils, tables, unittest]

import isonim/core/owner
import isonim/testing/mock_dom

import ../../../stories/codetracer_stories
import ../../../stories/agent_harbor_stories
import ../../views/isonim_agent_harbor_fleet_view
import ../../views/isonim_agent_harbor_session_tabs_view
import ../../views/isonim_agent_harbor_initiative_tabs_view
import ../../views/isonim_agent_harbor_initiatives_view
import ../../views/isonim_agent_harbor_control_center_view
import ../../views/isonim_agent_harbor_pie_view
from ../../views/agent_harbor_words import initiativeTooltip
import ../../../stories/agent_harbor_control_center_stories

const
  AgentHarborSheet = staticRead("../../../styles/components/agent_harbor.styl")
    ## The stylesheet the browser draws the session list with: the fill a
    ## hovered row takes is read off it.
  MenuBarSheet = staticRead("../../../styles/components/menu_bar.styl")
    ## The stylesheet the browser draws the caption bar with: the fill a
    ## resting `+N` chip's pie is drawn on is read off it.
  SessionTabsSheet = staticRead("../../../styles/components/session_tabs.styl")
    ## The stylesheet the browser draws a tab's fills with: at rest and
    ## under the pointer.
  PieInksSheet = staticRead("../../../styles/components/agent_harbor_pie_inks.styl")
    ## The committed pie inks sheet (`pieStylesheet`, written by
    ## `tools/stories/emit_pie_inks.nim`).

proc classes(n: MockNode): seq[string] =
  if n.kind != mnkElement or not n.attributes.hasKey("class"): return @[]
  n.attributes["class"].splitWhitespace

proc hasClass(n: MockNode; cls: string): bool = cls in n.classes

proc collectClass(n: MockNode; cls: string; into: var seq[MockNode]) =
  if n.isNil: return
  if n.hasClass(cls): into.add n
  for ch in n.children: collectClass(ch, cls, into)

proc byClass(n: MockNode; cls: string): seq[MockNode] = collectClass(n, cls, result)

proc attr(n: MockNode; name: string): string =
  if n.attributes.hasKey(name): n.attributes[name] else: ""

proc saysShare(words: string): bool =
  ## Whether `words` print a count or a share: a `%`, or a number, `/` and a
  ## number (`3/19`).
  if '%' in words: return true
  for i in 1 ..< words.high:
    if words[i] == '/' and words[i - 1] in Digits and words[i + 1] in Digits: return true

proc pieProblems(site: MockNode; pie: ProgressPie; ground: string; at: string): seq[string] =
  ## One site's pie against the viewmodel's, by the rules in the header,
  ## written out here rather than through the view's own helpers.
  let pies = site.byClass("ah-pie")
  if pies.len != 1:
    return @[at & " draws " & $pies.len & " pies, not one"]
  let d = pies[0]
  if d.attr("data-ah-pie-role") != $pie.role:
    result.add at & ": role " & d.attr("data-ah-pie-role") & ", not " & $pie.role
  let unknown = d.hasClass("ah-pie-unknown")
  if unknown == pie.known:
    result.add at & ": drawn " & (if unknown: "unknown" else: "known") &
               ", the viewmodel's pie is " & (if pie.known: "known" else: "unknown")
  if pie.known:
    let want = pie.fraction * 100.0
    let drawn = parseFloat(d.attr("data-ah-pie-p").strip(chars = {'%'}))
    if abs(drawn - want) > 0.001:
      result.add at & ": share " & d.attr("data-ah-pie-p") & ", not " & $want & "%"
  if d.attr("aria-label") != pie.label:
    result.add at & ": named '" & d.attr("aria-label") & "', not '" & pie.label & "'"
  if not d.hasClass("ah-pie-on-" & ground):
    result.add at & ": not on the " & ground & " ground: " & d.attr("class")

const AgentHarborSectionTitle = "CodeTracer/Agent Harbor"
  ## The section's title as its declaration names it (`codetracer_stories`;
  ## the terminal host's `AgentHarborSectionTitle`, which this suite does
  ## not import: it would pull the terminal into the web's unit).

proc agentHarborSection(): CodeTracerStorySection =
  for s in codeTracerStorySections():
    if s.title == AgentHarborSectionTitle: return s
  raise newException(ValueError, "no story section " & AgentHarborSectionTitle)

proc fleetProblems(fixture: string): (seq[string], int) =
  ## The fleet story `fixture` mounted, each row against its `FleetRow`:
  ## the problems, and the rows compared.
  let r = MockRenderer()
  var problems: seq[string]
  var rows = 0
  createRoot proc(done: proc()) =
    let vm = createFleetStoryVM(fixture)
    let view = renderAgentHarborFleetPanel[MockRenderer, MockNode](r, vm)
    let drawn = view.byClass("ah-fleet-row")
    let want = vm.rows
    if drawn.len != want.len:
      problems.add fixture & ": " & $drawn.len & " rows drawn, " & $want.len & " in the viewmodel"
    for i in 0 ..< min(drawn.len, want.len):
      let at = fixture & " row " & want[i].shortId
      let ground = if want[i].selected: pgSelectedRow else: pgPanel
      problems.add pieProblems(drawn[i], want[i].pie, $ground, at)
      if drawn[i].hasClass("ah-fleet-row-selected") != want[i].selected:
        problems.add at & ": drawn " & (if want[i].selected: "unselected" else: "selected") &
                     ", the viewmodel's row is " & (if want[i].selected: "selected" else: "not")
      if drawn[i].byClass("ah-fleet-dot").len > 0:
        problems.add at & ": still draws the status dot"
      for s in drawn[i].byClass("ah-fleet-status-label"):
        if saysShare(s.textContent): problems.add at & ": the status says a share: " & s.textContent
      inc rows
    vm.dispose()
    done()
  (problems, rows)

const StripWidthPx = 1440
  ## The strips' width: the laptop window the stories are captured at.

proc tabProblems(tab: MockNode; pie: ProgressPie; active: bool; at: string): seq[string] =
  ## A tab's one pie (`span.ah-tab-pie`, its first child) on its tab's
  ## ground, and no count or share on the tab.
  let hosts = tab.children.filterIt(it.hasClass("ah-tab-pie"))
  if hosts.len != 1:
    return @[at & ": " & $hosts.len & " pie holders, not one"]
  result = pieProblems(hosts[0], pie, $tabPieGround(active), at)
  if tab.byClass("ah-tab-progress").len > 0:
    result.add at & ": still prints its progress"
  for l in tab.byClass("session-tab-label"):
    if saysShare(l.textContent): result.add at & ": the label says a share: " & l.textContent

type ChipCount = object
  ## How many `+N` chips were compared: with a pie, and with none.
  pied, bare: int

proc chipProblems(view: MockNode; h: HiddenSummary; open: bool; at: string;
                  counted: var ChipCount): seq[string] =
  ## The strip's one `+N` chip (`.ah-tab-overflow-count`) against what it
  ## hides: one pie for a failed or waiting hidden tab, its role the most
  ## severe one's (a failure the error role, a wait the warning role), the
  ## unknown shape (a chip has no progress), named by the chip's words,
  ## inside the chip's pie holder; no pie for a chip hiding neither; never
  ## the old status mark; and the count `+N` still drawn.
  let chips = view.byClass("ah-tab-overflow-count")
  if chips.len != 1:
    return @[at & ": " & $chips.len & " +N chips, not one"]
  let chip = chips[0]
  if chip.byClass("ah-tab-mark").len > 0:
    result.add at & ": the chip still draws a status mark"
  if chip.textContent.strip != "+" & $h.hidden:
    result.add at & ": the chip says '" & chip.textContent.strip & "', not +" & $h.hidden
  if chip.attr("title") != chipTitle(h, "tab", "tabs"):
    result.add at & ": the chip's tooltip is '" & chip.attr("title") & "'"
  let want = chipPie(h, "tab", "tabs")
  let pies = chip.byClass("ah-pie")
  if h.severity == hsNone:
    inc counted.bare
    if want.isSome:
      result.add at & ": chipPie gives a pie to a chip hiding nothing that waits or failed"
    if pies.len > 0:
      result.add at & ": a chip hiding nothing that waits or failed draws " &
                 $pies.len & " pies"
    return
  inc counted.pied
  if want.isNone:
    return result & @[at & ": chipPie drew nothing for a chip hiding " & $h.severity]
  # The role, written out here: a failure over a wait.
  let role = if h.severity == hsFailed: prError else: prWarning
  if want.get.role != role:
    result.add at & ": chipPie's role " & $want.get.role & ", not " & $role
  if want.get.known:
    result.add at & ": chipPie claims a share"
  let hosts = chip.children.filterIt(it.hasClass("ah-chip-pie"))
  if hosts.len != 1:
    return result & @[at & ": " & $hosts.len & " chip pie holders, not one"]
  # At rest the inks of the strip the chip draws no fill over; open, the
  # generated per-theme class, whose inks are those of the ground the chip's
  # fill is in each theme (the suite below holds both).
  result.add pieProblems(chip, want.get, if open: OpenChipPieGround else: $pgStrip, at)
  if pies.len == 1 and pies[0].attr("aria-label") != chipTitle(h, "tab", "tabs"):
    result.add at & ": the pie is named '" & pies[0].attr("aria-label") & "', not the chip's words"
  if pies.len == 1 and not pies[0].hasClass("ah-pie-unknown"):
    result.add at & ": the chip's pie draws a wedge: " & pies[0].attr("class")

var chipsCompared: ChipCount
  ## Every chip the strip and bar stories drew, for the suite's floor.

const RingInkStep = 12
  ## How far, per channel, a pie's drawn 1px ring may be blended toward the
  ## fill and still be read as its ink (the layout judge's
  ## `RingInkTolerance`, which a capture's ring pixel is held to).

proc ringInk(ink, fill: string): string =
  ## `ink` as a 1px ring drawn on `fill` may show: each channel moved
  ## `RingInkStep` toward the fill's (never past it).
  result = "#"
  for i in 0 .. 2:
    let a = parseHexInt(ink[1 + 2 * i .. 2 + 2 * i])
    let b = parseHexInt(fill[1 + 2 * i .. 2 + 2 * i])
    let v = if b > a: min(b, a + RingInkStep) else: max(b, a - RingInkStep)
    result.add toHex(v, 2).toLowerAscii

proc chipInkProblems(ink, fill, at: string): seq[string] =
  ## A chip pie's ink against the fill drawn under it: the ink at the 3.3:1
  ## ink floor (`PieInkFloor`), its 1px ring as drawn (`ringInk`) at WCAG 2.2
  ## SC 1.4.11's 3:1 (`PieRingFloor`).
  let r = inkContrast(ink, fill)
  if r < PieInkFloor:
    result.add at & ": " & ink & " is " & formatFloat(r, ffDecimal, 2) & ":1 on " & fill &
      ", under the " & $PieInkFloor & ":1 ink floor"
  let ring = ringInk(ink, fill)
  let rr = inkContrast(ring, fill)
  if rr < PieRingFloor:
    result.add at & ": its ring " & ring & " is " & formatFloat(rr, ffDecimal, 2) & ":1 on " &
      fill & ", under the " & $PieRingFloor & ":1 ring floor"

proc chipRestProblems(p: AhPalette; ground: PieGround; fill, sheet: string): seq[string] =
  ## A resting chip whose pie takes `ground`'s inks, drawn on `fill`: the
  ## ground must be that fill, each role's ink the one resolved for the fill
  ## and held to the floors (`chipInkProblems`), and `sheet` must give the
  ## chip's pie class (`ah-pie-on-<ground>`) that ink in `p`'s theme.
  let at = $p.mode & " chip on " & $ground
  if p.pieGroundColour(ground) != fill:
    result.add at & ": the ground " & p.pieGroundColour(ground) & " is not the fill " & fill &
      " drawn under the chip"
  let wanted = p.roleInks(fill)
  for role in PieRole:
    let ink = p.pieInks(role, ground).wedge
    if ink != wanted[role]:
      result.add at & " " & $role & ": " & ink & ", not the ink resolved for " & fill & ", " &
        wanted[role]
    result.add chipInkProblems(ink, fill, at & " " & $role)
    let head = "\n.ah-pie-on-" & $ground & ".ah-pie-" & $role & "\n  --ah-pie-wedge: by-mode("
    let k = sheet.find(head)
    if k < 0:
      result.add at & " " & $role & ": the sheet has no rule for the chip's pie"
    else:
      let inks = sheet[k + head.len ..< sheet.find(")", k + head.len)].split(", ")
      let drawn = inks[if p.mode == dmDark: 0 else: 1]
      if drawn != wanted[role]:
        result.add at & " " & $role & ": the sheet draws " & drawn & ", not " & wanted[role]

type MenuCount = object
  ## How many dropdown items drew their one pie, per menu, and how many of
  ## them were the active item: a run whose items lost their pies fails the
  ## suite's floor as well as each item's own check.
  strip, bar, elsewhere, active: int

var menusCompared: MenuCount
  ## Every menu item the strip and bar stories drew, for the suite's floor.

proc menuItemProblems(item: MockNode; pie: ProgressPie; active: bool; at: string): seq[string] =
  ## One dropdown item (`.ah-tab-overflow-item`) against its session's or
  ## initiative's pie: one pie inside the item's pie holder, on the menu's
  ## ground (the window's surface) or, active, the active tab's; no old
  ## status mark; no count or share among its words.
  if item.byClass("ah-tab-mark").len > 0:
    result.add at & ": the item still draws a status mark"
  if item.byClass("ah-tab-progress").len > 0:
    result.add at & ": the item still prints its progress"
  if saysShare(item.textContent):
    result.add at & ": the item says a count or a share: " & item.textContent.strip
  if item.hasClass("active") != active:
    result.add at & ": drawn " & (if active: "inactive" else: "active") &
               ", its tab is " & (if active: "active" else: "not")
  let hosts = item.children.filterIt(it.hasClass("ah-menu-pie"))
  if hosts.len != 1:
    return result & @[at & ": " & $hosts.len & " pie holders, not one"]
  # Written out here: the dropdown is the window's surface, the active item
  # drawn in its tab's colours.
  result.add pieProblems(item, pie, $(if active: pgActiveTab else: pgWindow), at)
  if active: inc menusCompared.active

proc menuItemsOf(view: MockNode; menuClass: string): seq[MockNode] =
  ## The items of the open dropdown `menuClass` under `view`.
  for menu in view.byClass(menuClass):
    result.add menu.byClass("ah-tab-overflow-item")

type LineCount = object
  ## How many session lines drew their one pie: in the Initiatives panel
  ## (alone and in the control center), on each of the row grounds, and in
  ## the popup; and the popup headers compared. The suite's floor: a run
  ## whose lines lost their pies fails it as well as each line's own check.
  panel, band, selected, popup, headers: int

var linesCompared: LineCount

type InitiativeLineCount = object
  ## How many initiatives' own lines drew their one pie, on each of the row
  ## grounds (alone and in the control center). The suite's floor.
  panel, band, selected: int

var initiativesCompared: InitiativeLineCount

proc initiativeLineProblems(row: MockNode; want: InitiativeRow; ground: PieGround;
                            at: string): seq[string] =
  ## One initiative's line (`.ah-initiative-head`) against its row: no old
  ## mark and no `n/m · p%` on it; one pie, the row's (`InitiativeRow.pie`),
  ## in the pie holder after its fold control, on `ground`; its title still
  ## drawn; the row's tooltip its name and its pie's words, which say its
  ## milestones (`3 of 19 milestones, 16%`).
  let heads = row.byClass("ah-initiative-head")
  if heads.len != 1: return @[at & ": " & $heads.len & " lines, not one"]
  let head = heads[0]
  if head.byClass("ah-tab-mark").len > 0:
    result.add at & ": the line still draws a status mark"
  if row.byClass("ah-initiative-progress-text").len > 0:
    result.add at & ": the line still prints its progress"
  if saysShare(head.textContent):
    result.add at & ": the line says a count or a share: " & head.textContent.strip
  let titles = head.byClass("ah-initiative-title")
  if titles.len != 1 or titles[0].textContent != want.title:
    result.add at & ": its title is not drawn"
  let tip = initiativeTooltip(want)
  if row.attr("title") != tip:
    result.add at & ": its tooltip is '" & row.attr("title") & "', not '" & tip & "'"
  if want.pie.known and ($want.pie.done & " of " & $want.pie.total) notin row.attr("title"):
    result.add at & ": its tooltip does not say its milestones"
  let hosts = head.children.filterIt(it.hasClass("ah-line-pie"))
  if hosts.len != 1 or head.children.len < 2 or head.children[1] != hosts[0] or
     not head.children[0].hasClass("ah-initiative-fold"):
    return result & @[at & ": no pie holder after the fold control"]
  result.add pieProblems(hosts[0], want.pie, $ground, at)
  if head.byClass("ah-pie").len != 1:
    result.add at & ": " & $head.byClass("ah-pie").len & " pies on the line"

proc lineProblems(line: MockNode; item: SessionItem; ground: PieGround;
                  at: string): seq[string] =
  ## One session line (`.ah-initiative-session`) against its session: one
  ## pie in its pie holder (`.ah-line-pie`, its first child), the session's
  ## (`SessionItem.pie`), on `ground`; its title and its status word still
  ## drawn (the line's layout changes in a later step); no old status mark.
  if line.byClass("ah-tab-mark").len > 0:
    result.add at & ": the line still draws a status mark"
  let titles = line.byClass("ah-initiative-session-title")
  if titles.len != 1 or titles[0].textContent != item.title:
    result.add at & ": its title is not drawn"
  let words = line.byClass("ah-initiative-session-status")
  if words.len != 1 or words[0].textContent != item.statusLabel:
    result.add at & ": its status word '" & item.statusLabel & "' is not drawn"
  if line.children.len == 0 or not line.children[0].hasClass("ah-line-pie"):
    return result & @[at & ": no pie holder first on the line"]
  result.add pieProblems(line.children[0], item.pie, $ground, at)

proc initiativesPanelProblems(view: MockNode; vm: InitiativesVM; at: string): seq[string] =
  ## Every drawn initiative's own line against its row, and its session
  ## lines against its sessions: the first few (all, expanded; none,
  ## folded); each pie on its row's ground. Written
  ## out here, not through the view's own helper: the selected initiative is
  ## on the selected-row ground; every other row (`nth-child(even)`, an odd
  ## index) on the band; the rest on the panel.
  if vm.state.val != asReady: return
  let drawn = view.byClass("ah-initiative-row")
  let rows = vm.rows
  if drawn.len != rows.len:
    return @[at & ": " & $drawn.len & " initiatives drawn, " & $rows.len & " in the viewmodel"]
  for i, row in rows:
    let ground = if row.selected: pgSelectedRow elif i mod 2 == 1: pgBand else: pgPanel
    let own = initiativeLineProblems(drawn[i], row, ground, at & " " & row.id)
    if own.len == 0:
      case ground
      of pgSelectedRow: inc initiativesCompared.selected
      of pgBand: inc initiativesCompared.band
      else: inc initiativesCompared.panel
    result.add own
    var want: seq[SessionItem]
    if not row.folded:
      let shown = if row.expanded: row.sessions.len
                  else: min(row.sessions.len, InitiativeSessionLinesShown)
      for k in 0 ..< shown: want.add row.sessions[k]
    let lines = drawn[i].byClass("ah-initiative-session")
    if lines.len != want.len:
      result.add at & " " & row.id & ": " & $lines.len & " session lines drawn, " &
                 $want.len & " shown"
    for k in 0 ..< min(lines.len, want.len):
      let found = lineProblems(lines[k], want[k], ground,
                               at & " " & row.id & " line " & want[k].shortId)
      if found.len == 0 and lines[k].byClass("ah-pie").len == 1:
        case ground
        of pgSelectedRow: inc linesCompared.selected
        of pgBand: inc linesCompared.band
        else: inc linesCompared.panel
      result.add found

proc initiativesProblems(fixture: string): seq[string] =
  ## The Initiatives story `fixture` mounted, its lines against its rows.
  let r = MockRenderer()
  var problems: seq[string]
  createRoot proc(done: proc()) =
    let vm = createInitiativesStoryVM(fixture)
    let view = renderAgentHarborInitiativesPanel[MockRenderer, MockNode](r, vm)
    problems = initiativesPanelProblems(view, vm, fixture)
    vm.dispose()
    done()
  problems

proc controlCenterProblems(fixture: string): seq[string] =
  ## The control center story `fixture`: the Initiatives panel it holds,
  ## its lines against its own `InitiativesVM`.
  let r = MockRenderer()
  var problems: seq[string]
  createRoot proc(done: proc()) =
    let vm = createControlCenterStoryVM(fixture)
    let view = renderAgentHarborControlCenter[MockRenderer, MockNode](r, vm)
    let panels = view.byClass("agent-harbor-initiatives")
    if vm.initiatives.rows.len > 0 and panels.len != 1:
      problems.add fixture & ": " & $panels.len & " Initiatives panels"
    for panel in panels:
      problems.add initiativesPanelProblems(panel, vm.initiatives, "control center " & fixture)
    done()
  problems

proc popupProblems(view: MockNode; vm: InitiativeTabStripVM; tabs: seq[StripTab];
                   at: string): seq[string] =
  ## The hovered initiative's popup: its header's one pie, the pie of the
  ## tab it hangs from (the popup carries none of its own), and its session
  ## lines' pies, the sessions', every one on the popup's ground (the
  ## window's surface: `dropdown-surface()`); no old mark anywhere in it.
  let popups = view.byClass("ah-initiative-popup")
  let id = vm.popupId.val
  if id.len == 0:
    if popups.len > 0: result.add at & ": a popup with none hovered"
    return
  if popups.len != 1:
    return @[at & ": " & $popups.len & " popups, not one"]
  let popup = popups[0]
  var tab: StripTab
  var found = false
  for t in tabs:
    if t.kind == stkInitiative and t.id == id: (tab, found) = (t, true)
  if not found: return @[at & ": no initiative tab " & id]
  if popup.byClass("ah-tab-mark").len > 0:
    result.add at & ": the popup still draws a status mark"
  let heads = popup.byClass("ah-popup-head")
  if heads.len != 1 or heads[0].children.len == 0 or
     not heads[0].children[0].hasClass("ah-line-pie"):
    result.add at & ": no pie holder first in the popup's header"
  else:
    let found = pieProblems(heads[0].children[0], tab.pie, $pgWindow, at & " popup header")
    if found.len == 0: inc linesCompared.headers
    result.add found
  let want = vm.popupOf(id).sessions
  let lines = popup.byClass("ah-initiative-session")
  if lines.len != want.len:
    result.add at & ": " & $lines.len & " popup lines drawn, " & $want.len & " sessions"
  for k in 0 ..< min(lines.len, want.len):
    let found = lineProblems(lines[k], want[k], pgWindow, at & " popup line " & want[k].shortId)
    if found.len == 0 and lines[k].byClass("ah-pie").len == 1: inc linesCompared.popup
    result.add found

type ListCount = object
  ## How many session list pies were compared: rows (on the panel and on
  ## the selected-row ground), rail rows (likewise) and initiative nodes;
  ## and the nodes of no initiative, which draw none. The suite's floor.
  rowPanel, rowSelected, railPanel, railSelected, nodes, bareNodes: int

var listCompared: ListCount

proc listRowProblems(row: MockNode; tab: SessionItem; collapsed: bool; at: string): seq[string] =
  ## One row of the list against its session: one pie in its pie holder
  ## (`.ah-line-pie`, its first child), the session's (`SessionItem.pie`),
  ## on the fill drawn under the row, written out here: the active row on
  ## the selected-row ground (`.ah-session-row-active`), every other on the
  ## panel (`.ah-session-list`); drawn active exactly when its session is;
  ## on the rail, the pie alone; else its status word still drawn (the
  ## row's layout changes in a later step); never the old status mark.
  if row.byClass("ah-tab-mark").len > 0:
    result.add at & ": the row still draws a status mark"
  if row.hasClass("ah-session-row-rail") != collapsed:
    result.add at & ": drawn " & (if collapsed: "off" else: "on") & " the rail"
  if row.hasClass("ah-session-row-active") != tab.active:
    result.add at & ": drawn " & (if tab.active: "inactive" else: "active") &
               ", its session is " & (if tab.active: "active" else: "not")
  if not collapsed:
    let words = row.byClass("ah-session-row-status")
    if words.len != 1 or words[0].textContent != tab.statusLabel:
      result.add at & ": its status word '" & tab.statusLabel & "' is not drawn"
  if row.children.len == 0 or not row.children[0].hasClass("ah-line-pie"):
    return result & @[at & ": no pie holder first in the row"]
  let ground = if tab.active: pgSelectedRow else: pgPanel
  result.add pieProblems(row.children[0], tab.pie, $ground, at)
  if row.byClass("ah-pie").len != 1:
    result.add at & ": " & $row.byClass("ah-pie").len & " pies in the row"

proc groupNodeProblems(node: MockNode; group: SessionTabGroup; at: string): seq[string] =
  ## One initiative's node of the list against its group: no old mark and no
  ## `n/m` or `%` on its line; one pie, the group's (`SessionTabGroup.pie`),
  ## on the panel the node is drawn on, in the pie holder after its fold
  ## control; its tooltip its name and its pie's words, which say its
  ## milestones (`3 of 19 milestones, 16%`). The node of the sessions
  ## launched for no initiative draws no pie, its tooltip its name.
  if node.byClass("ah-tab-mark").len > 0:
    result.add at & ": the node still draws a status mark"
  if node.byClass("ah-tab-progress").len > 0:
    result.add at & ": the node still prints its progress"
  if saysShare(node.textContent):
    result.add at & ": the node says a count or a share: " & node.textContent.strip
  if group.planId.len == 0:
    if node.byClass("ah-pie").len > 0:
      result.add at & ": the node of no initiative draws a pie"
    if node.attr("title") != group.title:
      result.add at & ": its tooltip is '" & node.attr("title") & "', not its name"
    return
  let want = group.title & " \xC2\xB7 " & group.pie.label
  if node.attr("title") != want:
    result.add at & ": its tooltip is '" & node.attr("title") & "', not '" & want & "'"
  if group.pie.known and ($group.pie.done & " of " & $group.pie.total) notin node.attr("title"):
    result.add at & ": its tooltip does not say its milestones"
  let hosts = node.children.filterIt(it.hasClass("ah-line-pie"))
  if hosts.len != 1 or node.children.len < 2 or node.children[1] != hosts[0]:
    return result & @[at & ": no pie holder after the fold control"]
  result.add pieProblems(hosts[0], group.pie, $pgPanel, at)

proc sessionListProblems(fixture: string): seq[string] =
  ## The session list story `fixture` mounted, its rows and nodes against
  ## its groups.
  let r = MockRenderer()
  var problems: seq[string]
  createRoot proc(done: proc()) =
    let vm = createSessionListStoryVM(fixture)
    let view = renderAgentHarborSessionList[MockRenderer, MockNode](r, vm)
    if vm.state.val == asReady and vm.tabs.len > 0:
      let collapsed = vm.mode.val == tsmSidebar and vm.collapsed.val
      let headers = vm.grouped.val and not collapsed
      var wantRows: seq[SessionItem]
      var wantNodes: seq[SessionTabGroup]
      for g in vm.groups:
        if headers: wantNodes.add g
        if not (g.collapsed and headers): wantRows.add g.tabs
      let rows = view.byClass("ah-session-row")
      if rows.len != wantRows.len:
        problems.add fixture & ": " & $rows.len & " rows drawn, " & $wantRows.len & " shown"
      for i in 0 ..< min(rows.len, wantRows.len):
        let found = listRowProblems(rows[i], wantRows[i], collapsed,
                                    fixture & " row " & wantRows[i].shortId)
        if found.len == 0:
          if collapsed and wantRows[i].active: inc listCompared.railSelected
          elif collapsed: inc listCompared.railPanel
          elif wantRows[i].active: inc listCompared.rowSelected
          else: inc listCompared.rowPanel
        problems.add found
      let nodes = view.byClass("ah-session-group-header")
      if nodes.len != wantNodes.len:
        problems.add fixture & ": " & $nodes.len & " initiative nodes drawn, " &
                     $wantNodes.len & " groups"
      for i in 0 ..< min(nodes.len, wantNodes.len):
        let found = groupNodeProblems(nodes[i], wantNodes[i],
                                      fixture & " node " & wantNodes[i].title)
        if found.len == 0:
          if wantNodes[i].planId.len > 0: inc listCompared.nodes
          else: inc listCompared.bareNodes
        problems.add found
    vm.dispose()
    done()
  problems

proc sessionTabsProblems(fixture: string): (seq[string], int) =
  ## The session strip story `fixture`, each drawn tab against its session.
  let r = MockRenderer()
  var problems: seq[string]
  var tabs = 0
  createRoot proc(done: proc()) =
    let vm = createSessionTabsStoryVM(fixture)
    vm.stripWidthPx.val = StripWidthPx
    let view = renderAgentHarborTabStrip[MockRenderer, MockNode](r, vm)
    let items = vm.tabs
    for t in view.byClass("ah-tab"):
      if t.hasClass("ah-tab-notice") or t.attr("id").len == 0: continue
      var found = false
      for item in items:
        if t.attr("id") == "ah-tab-" & item.shortId:
          problems.add tabProblems(t, item.pie, item.active, fixture & " tab " & item.shortId)
          found = true
          inc tabs
      if not found: problems.add fixture & ": a tab no session draws: " & t.attr("id")
    let overflow = if vm.mode.val == tsmMultiLine: newSeq[int]() else: vm.singleLine.overflow
    if overflow.len > 0:
      var attentions: seq[SessionAttention]
      for i in overflow: attentions.add items[i].attention
      problems.add chipProblems(view, hiddenSessions(attentions), vm.overflowOpen.val,
                                fixture & " +N", chipsCompared)
    elif view.byClass("ah-tab-overflow-count").len > 0:
      problems.add fixture & ": a +N chip with nothing hidden"
    # The `+N` menu's items, in the menu's order, each against its session.
    # The strip builds its menu whether or not it is open (the stylesheet
    # shows it on `.overflow-open`), so every hidden tab has its item.
    let drawnItems = view.menuItemsOf("session-tab-overflow-menu")
    var wantItems: seq[SessionItem]
    for i in overflow: wantItems.add items[i]
    if drawnItems.len != wantItems.len:
      problems.add fixture & ": " & $drawnItems.len & " menu items drawn, " &
                   $wantItems.len & " hidden"
    for i in 0 ..< min(drawnItems.len, wantItems.len):
      if drawnItems[i].byClass("ah-pie").len == 1: inc menusCompared.strip
      problems.add menuItemProblems(drawnItems[i], wantItems[i].pie, wantItems[i].active,
                                    fixture & " menu item " & wantItems[i].shortId)
    vm.dispose()
    done()
  (problems, tabs)

proc initiativeTabsProblems(fixture: string): (seq[string], int) =
  ## The initiative bar story `fixture`, each drawn tab (in the bar's order)
  ## against its initiative or session.
  let r = MockRenderer()
  var problems: seq[string]
  var tabs = 0
  createRoot proc(done: proc()) =
    let vm = createInitiativeTabsStoryVM(fixture)
    vm.stripWidth.val = StripWidthPx
    let view = renderAgentHarborInitiativeTabBar[MockRenderer, MockNode](r, vm)
    let want = vm.tabs
    var visible: seq[StripTab]
    for i in vm.singleLine.visible: visible.add want[i]
    var drawn: seq[MockNode]
    for bar in view.byClass("ah-initiative-tab-bar"):
      for t in bar.byClass("ah-tab"):
        if t.hasClass("session-tab") and not t.hasClass("ah-tab-notice"): drawn.add t
    if drawn.len != visible.len:
      problems.add fixture & ": " & $drawn.len & " tabs drawn, " & $visible.len & " shown"
    for i in 0 ..< min(drawn.len, visible.len):
      problems.add tabProblems(drawn[i], visible[i].pie, visible[i].active,
                               fixture & " bar tab " & visible[i].title)
      inc tabs
    let overflow = vm.singleLine.overflow
    let bars = view.byClass("ah-initiative-tab-bar")
    if overflow.len > 0:
      if bars.len != 1: problems.add fixture & ": " & $bars.len & " bars"
      else:
        problems.add chipProblems(bars[0], hiddenBarTabs(want, overflow),
                                  vm.overflowOpen.val, fixture & " bar +N", chipsCompared)
    elif view.byClass("ah-tab-overflow-count").len > 0:
      problems.add fixture & ": a +N chip with nothing hidden"
    # The `+N` menu's items, in the menu's order, each against its tab.
    let barItems = view.menuItemsOf("ah-overflow-menu")
    var wantBar: seq[StripTab]
    if vm.overflowOpen.val:
      for i in overflow: wantBar.add want[i]
    if barItems.len != wantBar.len:
      problems.add fixture & ": " & $barItems.len & " +N menu items drawn, " &
                   $wantBar.len & " hidden"
    for i in 0 ..< min(barItems.len, wantBar.len):
      if barItems[i].byClass("ah-pie").len == 1: inc menusCompared.bar
      let at = fixture & " +N menu item " & wantBar[i].title
      problems.add menuItemProblems(barItems[i], wantBar[i].pie, wantBar[i].active, at)
      if barItems[i].attr("title") != wantBar[i].tooltip:
        problems.add at & ": its tooltip is '" & barItems[i].attr("title") & "'"
    # The sessions-elsewhere menu's items, each against its session.
    let elsewhereItems = view.menuItemsOf("ah-elsewhere-menu")
    let entries = if vm.elsewhereOpen.val: vm.elsewhere else: @[]
    if elsewhereItems.len != entries.len:
      problems.add fixture & ": " & $elsewhereItems.len & " elsewhere items drawn, " &
                   $entries.len & " listed"
    for i in 0 ..< min(elsewhereItems.len, entries.len):
      if elsewhereItems[i].byClass("ah-pie").len == 1: inc menusCompared.elsewhere
      problems.add menuItemProblems(elsewhereItems[i], entries[i].item.pie, false,
                                    fixture & " elsewhere item " & entries[i].item.shortId)
    # The popup of the hovered initiative, its header and its lines.
    problems.add popupProblems(view, vm, want, fixture)
    vm.dispose()
    done()
  (problems, tabs)

type InkRule = object
  ## One rule of the generated pie inks sheet that sets a pie's inks: its
  ## selector, its specificity and its `by-mode(<Dark>, <Light>)` inks.
  selector: string
  specificity: int
  wedge, edge: array[DesignMode, string]

proc byModeOf(value: string): array[DesignMode, string] =
  ## `by-mode(<Dark>, <Light>)`'s two colours.
  let open = value.find("by-mode(")
  let close = value.rfind(')')
  doAssert open >= 0 and close > open, "not a by-mode value: " & value
  let parts = value[open + "by-mode(".len ..< close].split(',')
  doAssert parts.len == 2, "not a two-mode value: " & value
  result[dmDark] = parts[0].strip
  result[dmLight] = parts[1].strip

proc compoundSupported(compound: string): bool =
  ## Whether `compound` is of the grammar the generated sheet's pie rules are
  ## written in, which `compoundMatches` reads: classes (`.x`), negated
  ## classes (`:not(.x)`) and `:hover`.
  var i = 0
  while i < compound.len:
    if compound.continuesWith(":not(.", i):
      let close = compound.find(')', i)
      if close < 0: return false
      i = close + 1
    elif compound.continuesWith(":hover", i):
      i += ":hover".len
    elif compound[i] == '.':
      inc i
      while i < compound.len and compound[i] notin {'.', ':'}: inc i
    else:
      return false
  compound.len > 0

proc inkRules(sheet: string): (seq[InkRule], seq[string]) =
  ## The rules of `sheet` that set a pie's wedge ink, in the sheet's order,
  ## and the selectors of any such rule written outside the grammar this
  ## test reads (a selector list is split into its selectors).
  var selectors: seq[string]
  var open = false
  for line in sheet.splitLines:
    if line.len == 0 or line.startsWith("//"): continue
    if line[0] != ' ':
      if not open: selectors.setLen(0)
      for s in line.split(','):
        if s.strip.len > 0: selectors.add s.strip
      open = line.endsWith(",")
    elif line.startsWith("  --ah-pie-wedge: ") or line.startsWith("  --ah-pie-edge: "):
      let wedge = line.startsWith("  --ah-pie-wedge: ")
      for s in selectors:
        var found = -1
        for i, rule in result[0]:
          if rule.selector == s: found = i
        if found < 0 or wedge:
          let parts = s.splitWhitespace
          if not parts.allIt(it == ">" or compoundSupported(it)):
            if s notin result[1]: result[1].add s
            continue
          result[0].add InkRule(selector: s,
            specificity: s.count('.') + s.count(":hover"))
          found = result[0].high
        if wedge: result[0][found].wedge = byModeOf(line)
        else: result[0][found].edge = byModeOf(line)

proc hoverOn(n, hovered: MockNode): bool =
  ## Whether `:hover` matches `n` with the pointer over `hovered`: the
  ## element under the pointer and each of its ancestors
  ## (https://www.w3.org/TR/selectors-4/#the-hover-pseudo).
  var a = hovered
  while not a.isNil:
    if a == n: return true
    a = a.parent

proc compoundMatches(n: MockNode; compound: string; hovered: MockNode): bool =
  ## Whether `n` matches `compound`, of the grammar `compoundSupported` reads.
  if n.isNil or n.kind != mnkElement: return false
  var i = 0
  while i < compound.len:
    if compound.continuesWith(":not(.", i):
      let close = compound.find(')', i)
      if n.hasClass(compound[i + ":not(.".len ..< close]): return false
      i = close + 1
    elif compound.continuesWith(":hover", i):
      if not n.hoverOn(hovered): return false
      i += ":hover".len
    else:
      var j = i + 1
      while j < compound.len and compound[j] notin {'.', ':'}: inc j
      if not n.hasClass(compound[i + 1 ..< j]): return false
      i = j
  true

proc matchesFrom(n: MockNode; parts: seq[string]; k: int; hovered: MockNode): bool =
  ## Whether `n` matches the selector `parts[0 .. k]` (compounds and `>`
  ## combinators; adjacent compounds are joined by a descendant combinator).
  if not compoundMatches(n, parts[k], hovered): return false
  if k == 0: return true
  if parts[k - 1] == ">": return matchesFrom(n.parent, parts, k - 2, hovered)
  var a = n.parent
  while not a.isNil:
    if matchesFrom(a, parts, k - 1, hovered): return true
    a = a.parent

proc winningRule(rules: seq[InkRule]; pie, hovered: MockNode): int =
  ## The index of the rule that sets `pie`'s inks with the pointer over
  ## `hovered`: of the rules that match it, the most specific, the later on a
  ## tie (CSS Cascade 4 §6.4, https://www.w3.org/TR/css-cascade-4/#cascade-sort);
  ## -1 for none.
  result = -1
  for i, rule in rules:
    let parts = rule.selector.splitWhitespace
    if matchesFrom(pie, parts, parts.high, hovered) and
       (result < 0 or rule.specificity >= rules[result].specificity):
      result = i

proc hoveredBarInkProblems(view, hovered: MockNode; sheet, at: string): seq[string] =
  ## Every pie of the initiative bar `view`, drawn with the pointer over the
  ## initiative tab `hovered` and its popup open, given the inks `sheet`'s
  ## winning rule sets for it, for every role (the pie's role class set to
  ## each in turn) and in each theme: the tab's own pie (the child of its pie
  ## holder) the hover fill's inks (`hoveredTabPieGround`), held to the
  ## floors on that fill (`chipInkProblems`); the popup's pies the window's
  ## (`PopupPieGround`), held to the floors on the window; every other pie
  ## its own ground's rule, which no pointer changes.
  let (rules, unread) = inkRules(sheet)
  for s in unread: result.add at & ": a pie ink rule this test cannot read: " & s
  for pie in view.byClass("ah-pie"):
    let own = not pie.parent.isNil and pie.parent.hasClass("ah-tab-pie") and
              pie.parent.parent == hovered
    var inPopup = false
    var a = pie.parent
    while not a.isNil:
      if a.hasClass("ah-initiative-popup"): inPopup = true
      a = a.parent
    let what = if own: "the tab's own pie" elif inPopup: "a popup pie" else: "another pie"
    let grounds = pie.classes.filterIt(it.startsWith("ah-pie-on-"))
    if grounds.len != 1:
      result.add at & ": " & what & " carries " & $grounds.len & " ground classes"
      continue
    let ground = grounds[0]["ah-pie-on-".len .. ^1]
    let drawnRole = pie.attr("data-ah-pie-role")
    let drawnClass = pie.attr("class")
    if ("ah-pie-" & drawnRole) notin pie.classes:
      result.add at & ": " & what & " lacks its role's class ah-pie-" & drawnRole
      continue
    for role in PieRole:
      pie.attributes["class"] = drawnClass.splitWhitespace.mapIt(
        if it == "ah-pie-" & drawnRole: "ah-pie-" & $role else: it).join(" ")
      let won = winningRule(rules, pie, hovered)
      if won < 0:
        result.add at & ": " & what & " " & $role & " takes no ink rule"
        continue
      let rule = rules[won]
      for mode in DesignMode:
        let p = ahPalette(mode)
        let side = at & " " & ($mode).toLowerAscii & " " & what & " " & $role
        if own:
          let fill = DesignTokenHex[dtColorsUiSurfacePrimarySecondaryHover][mode]
          let want = p.pieInks(role, p.hoveredTabPieGround).wedge
          if rule.wedge[mode] != want or rule.edge[mode] != want:
            result.add side & ": takes " & rule.wedge[mode] & " (" & rule.selector &
                       "), not the hover fill's " & want
          result.add chipInkProblems(rule.wedge[mode], fill, side)
        elif inPopup:
          let want = p.pieInks(role, PopupPieGround).wedge
          if ground != $PopupPieGround or rule.wedge[mode] != want or rule.edge[mode] != want:
            result.add side & ": takes " & rule.wedge[mode] & " (" & rule.selector &
                       ") on " & ground & ", not the popup's " & want
          result.add chipInkProblems(rule.wedge[mode], p.pieGroundColour(PopupPieGround), side)
      if not own and rule.selector != ".ah-pie-on-" & ground & ".ah-pie-" & $role:
        result.add at & " " & what & " " & $role & ": takes " & rule.selector &
                   ", not its ground's own rule"
    pie.attributes["class"] = drawnClass

suite "CTF-P1d: the web draws each site's pie from its viewmodel":
  test "the fleet: every row of every fleet story":
    var problems: seq[string]
    var stories, rows = 0
    for story in agentHarborSection().stories:
      if story.surface != "agent-harbor-fleet" or isPlaybackStory(story.surface, story.fixture):
        continue
      let (found, compared) = fleetProblems(story.fixture)
      problems.add found
      rows += compared
      inc stories
    for p in problems: echo "  ", p
    check problems.len == 0
    # The section's fleet stories (`fleetFixtures`), every one mounted, and
    # rows drawn: a family that lost its stories cannot pass by drawing none.
    check stories == fleetFixtures.len
    check rows > 0

  test "every tab of every session strip and initiative bar story":
    var problems: seq[string]
    var strips, bars, tabs = 0
    for story in agentHarborSection().stories:
      if isPlaybackStory(story.surface, story.fixture): continue
      case story.surface
      of "agent-harbor-session-tabs":
        let (found, n) = sessionTabsProblems(story.fixture)
        problems.add found
        tabs += n
        inc strips
      of "agent-harbor-initiative-tabs":
        let (found, n) = initiativeTabsProblems(story.fixture)
        problems.add found
        tabs += n
        inc bars
      else: discard
    for p in problems: echo "  ", p
    check problems.len == 0
    check strips > 0 and bars > 0 and tabs > 0
    # Chips were compared, with a pie and without one: a story set that lost
    # its hidden failure, or every chip hiding nothing, cannot pass by
    # comparing none.
    echo "  +N chips compared: ", chipsCompared.pied, " with a pie, ",
         chipsCompared.bare, " without"
    check chipsCompared.pied > 0 and chipsCompared.bare > 0
    # Every dropdown's items were compared: a story set whose menus closed, or
    # whose items lost their pies, cannot pass by comparing none.
    echo "  menu items compared: ", menusCompared.strip, " in the strip's +N menu, ",
         menusCompared.bar, " in the bar's, ", menusCompared.elsewhere,
         " in the elsewhere menu (", menusCompared.active, " active)"
    check menusCompared.strip > 0 and menusCompared.bar > 0 and menusCompared.elsewhere > 0

  test "every initiative line and session line of the Initiatives panel, alone and in the control center":
    var problems: seq[string]
    var panels, centers = 0
    for story in agentHarborSection().stories:
      if isPlaybackStory(story.surface, story.fixture): continue
      case story.surface
      of "agent-harbor-initiatives":
        problems.add initiativesProblems(story.fixture)
        inc panels
      of ControlCenterSurfaceName:
        problems.add controlCenterProblems(story.fixture)
        inc centers
      else: discard
    for p in problems: echo "  ", p
    check problems.len == 0
    check panels > 0 and centers > 0
    # Lines were compared on each of the row grounds, and the popups' headers
    # and lines (the bar's stories, above): a story set whose lines lost
    # their pies, or no longer drew a row on one ground, cannot pass by
    # comparing none.
    echo "  session lines compared: ", linesCompared.panel, " on the panel, ",
         linesCompared.band, " on the band, ", linesCompared.selected,
         " on the selected row, ", linesCompared.popup, " in a popup (",
         linesCompared.headers, " popup headers)"
    check linesCompared.panel > 0 and linesCompared.band > 0 and linesCompared.selected > 0
    check linesCompared.popup > 0 and linesCompared.headers > 0
    # The initiatives' own lines, on each of the row grounds.
    echo "  initiative lines compared: ", initiativesCompared.panel, " on the panel, ",
         initiativesCompared.band, " on the band, ", initiativesCompared.selected,
         " on the selected row"
    check initiativesCompared.panel > 0 and initiativesCompared.band > 0 and
          initiativesCompared.selected > 0

  test "every row, rail row and initiative node of every session list story":
    var problems: seq[string]
    var stories = 0
    for story in agentHarborSection().stories:
      if story.surface != "agent-harbor-session-list" or
         isPlaybackStory(story.surface, story.fixture):
        continue
      problems.add sessionListProblems(story.fixture)
      inc stories
    for p in problems: echo "  ", p
    check problems.len == 0
    check stories == sessionListFixtures.len
    # Pies were compared on each ground a row is drawn on, on the rail, and
    # on the initiative nodes: a story set whose rows lost their pies, or no
    # longer drew a row on one ground, cannot pass by comparing none.
    echo "  session list pies compared: ", listCompared.rowPanel, " rows on the panel, ",
         listCompared.rowSelected, " on the selected row, ", listCompared.railPanel,
         " rail rows on the panel, ", listCompared.railSelected, " on the selected row, ",
         listCompared.nodes, " initiative nodes (", listCompared.bareNodes,
         " nodes of no initiative, without one)"
    check listCompared.rowPanel > 0 and listCompared.rowSelected > 0
    check listCompared.railPanel > 0 and listCompared.railSelected > 0
    check listCompared.nodes > 0

  test "a session list pie takes the inks of the fill drawn under it, in each theme":
    # Written out here: the list is the panel's surface
    # (`colors-ui-surface-base-panel`), the active row the selected-row
    # ground (`by-mode(#3c3c3c, surface-primary-secondary-hover)`), an
    # initiative's node the panel; GPUI's focused node the tertiary surface.
    # Those are the grounds the views name, and every role's ink on them
    # holds the 3.3:1 ink floor (`PieInkFloor`).
    for mode in DesignMode:
      let p = ahPalette(mode)
      let panel = DesignTokenHex[dtColorsUiSurfaceBasePanel][mode]
      let selected = if mode == dmDark: "#3c3c3c"
                     else: DesignTokenHex[dtColorsUiSurfacePrimarySecondaryHover][mode]
      let tertiary = DesignTokenHex[dtColorsUiSurfacePrimaryTertiary][mode]
      check p.pieGroundColour(sessionRowPieGround(false)) == panel
      check p.pieGroundColour(sessionRowPieGround(true)) == selected
      check p.pieGroundColour(SessionGroupPieGround) == panel
      check p.pieGroundColour(p.sessionGroupPieGround(false)) == panel
      check p.pieGroundColour(p.sessionGroupPieGround(true)) == tertiary
      for (g, fill) in [(sessionRowPieGround(false), panel), (sessionRowPieGround(true), selected),
                        (p.sessionGroupPieGround(true), tertiary)]:
        for role in PieRole:
          check inkContrast(p.pieInks(role, g).wedge, fill) >= PieInkFloor

  test "a hovered session list row's pie takes the inks of the hover fill, in each theme":
    # The fill a hovered row draws is read off the stylesheet the browser
    # draws (`.ah-session-row`'s `&:hover` background), so a change of that
    # fill shows here; its colour must be the ground the palette names for
    # a hovered row (`hoveredSessionRowPieGround`), and every role's ink on
    # it holds the 3.3:1 ink floor (`PieInkFloor`). The committed sheet the
    # browser loads carries those inks for the hovered row's pie
    # (`HoveredSessionRowPieSelector`): the StoryBook render check reads the
    # same off the browser's computed colours under a real pointer. GPUI and
    # the terminal draw no hover fill under a row; their cover tests hold that.
    let rowRule = AgentHarborSheet.find("\n.ah-session-row\n")
    check rowRule >= 0
    const HoverFill = "\n  &:hover\n    background: "
    let hoverAt = AgentHarborSheet.find(HoverFill, rowRule)
    let nextRule = AgentHarborSheet.find("\n.", rowRule + 1)
    check hoverAt > rowRule and hoverAt < nextRule
    let tokenAt = hoverAt + HoverFill.len
    let token = AgentHarborSheet[tokenAt ..< AgentHarborSheet.find('\n', tokenAt)]
    check token == "colors-ui-surface-primary-secondary-hover"
    let sheet = pieStylesheet()
    for role in PieRole:
      var inks: array[DesignMode, string]
      for mode in DesignMode:
        let p = ahPalette(mode)
        let fill = DesignTokenHex[dtColorsUiSurfacePrimarySecondaryHover][mode]
        let g = p.hoveredSessionRowPieGround
        check p.pieGroundColour(g) == fill
        inks[mode] = p.pieInks(role, g).wedge
        let ratio = inkContrast(inks[mode], fill)
        echo "  hovered row, ", mode, ", ", role, ": ", inks[mode], " on ", fill, " ",
             formatFloat(ratio, ffDecimal, 2), ":1"
        check ratio >= PieInkFloor
      let rule = HoveredSessionRowPieSelector & ".ah-pie-" & $role & "\n" &
        "  --ah-pie-wedge: by-mode(" & inks[dmDark] & ", " & inks[dmLight] & ")\n" &
        "  --ah-pie-edge: by-mode(" & inks[dmDark] & ", " & inks[dmLight] & ")\n"
      check rule in sheet
      check rule in PieInksSheet
    # The rule names the ground a row rests on, so it overrides that ground's
    # inks only under the pointer.
    check HoveredSessionRowPieSelector.endsWith(".ah-pie-on-" & $sessionRowPieGround(false))

  test "a session line's pie takes the inks of the fill drawn under it, in each theme":
    # Written out here: an initiative's row is the panel's surface
    # (`colors-ui-surface-base-panel`), every other one banded
    # (`by-mode(surface-primary-secondary-hover, surface-base-card)`), the
    # selected one on the selected-row ground (`by-mode(#3c3c3c,
    # surface-primary-secondary-hover)`); the popup is the window's surface
    # (`dropdown-surface()`). Those are the grounds the views name, and every
    # role's ink on them holds the 3.3:1 ink floor (`PieInkFloor`).
    for mode in DesignMode:
      let p = ahPalette(mode)
      let panel = DesignTokenHex[dtColorsUiSurfaceBasePanel][mode]
      let band = if mode == dmDark: DesignTokenHex[dtColorsUiSurfacePrimarySecondaryHover][mode]
                 else: DesignTokenHex[dtColorsUiSurfaceBaseCard][mode]
      let selected = if mode == dmDark: "#3c3c3c"
                     else: DesignTokenHex[dtColorsUiSurfacePrimarySecondaryHover][mode]
      let window = DesignTokenHex[dtColorsUiSurfacePrimaryDefault][mode]
      check p.pieGroundColour(initiativeLinePieGround(false, 0)) == panel
      check p.pieGroundColour(initiativeLinePieGround(false, 1)) == band
      check p.pieGroundColour(initiativeLinePieGround(true, 1)) == selected
      check p.pieGroundColour(PopupPieGround) == window
      for (g, fill) in [(pgPanel, panel), (pgBand, band), (pgSelectedRow, selected),
                        (PopupPieGround, window)]:
        for role in PieRole:
          check inkContrast(p.pieInks(role, g).wedge, fill) >= PieInkFloor

  test "a hovered initiative row's pies take the inks of the hover fill, in each theme":
    # The fill a hovered initiative row draws is read off the stylesheet the
    # browser draws (`.ah-initiative-row`'s `&:hover` background); its colour
    # must be the ground the palette names for a hovered row
    # (`hoveredInitiativeRowPieGround`), and every role's ink on it holds the
    # 3.3:1 ink floor (`PieInkFloor`). The committed sheet carries those
    # inks for the pies of a row resting on the panel and on the band (its
    # own and its session lines'): the inks a row rests in do not hold the
    # floor on Light's hover fill. GPUI and the terminal draw no hover fill
    # under a row; their cover tests hold that.
    let rowRule = AgentHarborSheet.find("\n.ah-initiative-row\n")
    check rowRule >= 0
    const HoverFill = "\n  &:hover\n    background: "
    let hoverAt = AgentHarborSheet.find(HoverFill, rowRule)
    let nextRule = AgentHarborSheet.find("\n.", rowRule + 1)
    check hoverAt > rowRule and hoverAt < nextRule
    let tokenAt = hoverAt + HoverFill.len
    let token = AgentHarborSheet[tokenAt ..< AgentHarborSheet.find('\n', tokenAt)]
    check token == "colors-ui-surface-primary-secondary-hover"
    let sheet = pieStylesheet()
    for role in PieRole:
      var inks: array[DesignMode, string]
      for mode in DesignMode:
        let p = ahPalette(mode)
        let fill = DesignTokenHex[dtColorsUiSurfacePrimarySecondaryHover][mode]
        let g = p.hoveredInitiativeRowPieGround
        check p.pieGroundColour(g) == fill
        inks[mode] = p.pieInks(role, g).wedge
        let ratio = inkContrast(inks[mode], fill)
        # What a row's resting inks would measure on the fill: the reason
        # the hovered rules exist.
        let rest = min(inkContrast(p.pieInks(role, pgPanel).wedge, fill),
                       inkContrast(p.pieInks(role, pgBand).wedge, fill))
        echo "  hovered initiative row, ", mode, ", ", role, ": ", inks[mode], " on ", fill,
             " ", formatFloat(ratio, ffDecimal, 2), ":1 (resting inks ",
             formatFloat(rest, ffDecimal, 2), ":1)"
        check ratio >= PieInkFloor
      for selector in HoveredInitiativeRowPieSelectors:
        let rule = selector & ".ah-pie-" & $role & "\n" &
          "  --ah-pie-wedge: by-mode(" & inks[dmDark] & ", " & inks[dmLight] & ")\n" &
          "  --ah-pie-edge: by-mode(" & inks[dmDark] & ", " & inks[dmLight] & ")\n"
        check rule in sheet
        check rule in PieInksSheet
    # The rules name the grounds a row that is not selected rests on, so
    # they override those grounds' inks only under the pointer; the
    # selected row keeps its fill and its inks.
    var rested: seq[string]
    for sel in HoveredInitiativeRowPieSelectors:
      check sel.startsWith(".ah-initiative-row:not(.ah-initiative-row-selected):hover ")
      rested.add sel[sel.rfind(' ') + 1 .. ^1]
    check rested == @[".ah-pie-on-" & $initiativeLinePieGround(false, 0),
                      ".ah-pie-on-" & $initiativeLinePieGround(false, 1)]

  test "a dropdown item's pie takes the inks of the fill drawn under it, in each theme":
    # Written out here: a dropdown is the window's surface
    # (`dropdown-surface-chrome()`, surface-primary-default), its active
    # item in its tab's colours (`.session-tab-overflow-item.active`:
    # `by-mode(#3c3c3c, surface-primary-tertiary)`). Those are the grounds
    # `menuItemPieGround` names, and every role's ink on them holds the 3.3:1
    # ink floor (`PieInkFloor`) in both themes.
    for mode in DesignMode:
      let p = ahPalette(mode)
      let window = DesignTokenHex[dtColorsUiSurfacePrimaryDefault][mode]
      let active = if mode == dmDark: "#3c3c3c" else: DesignTokenHex[dtColorsUiSurfacePrimaryTertiary][mode]
      check p.pieGroundColour(menuItemPieGround(false)) == window
      check p.pieGroundColour(menuItemPieGround(true)) == active
      for role in PieRole:
        check inkContrast(p.pieInks(role, menuItemPieGround(false)).wedge, window) >= PieInkFloor
        check inkContrast(p.pieInks(role, menuItemPieGround(true)).wedge, active) >= PieInkFloor

  test "the open chip's pie takes the inks of the fill drawn under it, in each theme":
    # The open chip's fill is the tertiary surface (`.overflow-open
    # .ah-tab-overflow-count`). Written out here: that colour is the ground
    # `chipPieGround` names, in each theme, and the generated sheet's
    # `ah-pie-on-open-chip` rules carry that ground's inks, each at the 3.3:1
    # ink floor (`PieInkFloor`) on the fill (the StoryBook play check reads the same off the
    # browser's computed colours).
    let sheet = pieStylesheet()
    for role in PieRole:
      var inks: array[DesignMode, string]
      for mode in DesignMode:
        let p = ahPalette(mode)
        let g = p.chipPieGround(true)
        check p.pieGroundColour(g) == p.tertiary
        inks[mode] = p.pieInks(role, g).wedge
        check inkContrast(inks[mode], p.tertiary) >= PieInkFloor
      let rule = ".ah-pie-on-" & OpenChipPieGround & ".ah-pie-" & $role & "\n" &
        "  --ah-pie-wedge: by-mode(" & inks[dmDark] & ", " & inks[dmLight] & ")\n"
      check rule in sheet

  test "the resting chip's pie takes the inks of the strip it is drawn on, in each theme":
    # Written out here: a chip whose menu is closed draws no fill
    # (`.ah-tab-strip .ah-tab-overflow-count`: transparent), so its pie is
    # drawn on the caption bar the strip sits in (`#menu`, `menu_bar.styl`:
    # `by-mode(colors-ui-surface-primary-default,
    # colors-ui-surface-base-canvas)`), #e4e2df in Light. That fill must be
    # the colour of the ground `chipPieGround` names, and the inks the chip
    # draws (the generated sheet's `ah-pie-on-<ground>` rules) must be the
    # inks resolved for that fill, each at the 3.3:1 ink floor
    # (`PieInkFloor`) and its 1px ring, blended toward the fill as far as the
    # layout judge allows (`ringInk`), at 3:1 (`PieRingFloor`). The
    # StoryBook play check reads the same off the browser's computed colours.
    # The `#menu` rules' own fills (a top-level rule ends where the next
    # unindented line starts).
    const BarFill = "\n  background-color: "
    var fills: seq[string]
    var at = MenuBarSheet.find("\n#menu\n")
    while at >= 0:
      var stop = at + 1
      while true:
        stop = MenuBarSheet.find('\n', stop + 1)
        if stop < 0 or stop + 1 >= MenuBarSheet.len or
           MenuBarSheet[stop + 1] notin {' ', '\n'}: break
      let body = MenuBarSheet[at ..< (if stop < 0: MenuBarSheet.len else: stop)]
      let k = body.find(BarFill)
      if k >= 0: fills.add body[k + BarFill.len ..< body.find('\n', k + BarFill.len)]
      at = MenuBarSheet.find("\n#menu\n", at + 1)
    check fills == @["by-mode(colors-ui-surface-primary-default, colors-ui-surface-base-canvas)"]
    let strip: array[DesignMode, string] = [
      DesignTokenHex[dtColorsUiSurfacePrimaryDefault][dmDark],
      DesignTokenHex[dtColorsUiSurfaceBaseCanvas][dmLight]]
    check strip[dmLight] == "#e4e2df"
    let sheet = pieStylesheet()
    for mode in DesignMode:
      let p = ahPalette(mode)
      let g = p.chipPieGround(false)
      check g == pgStrip
      checkpoint $mode & ": the chip's ground " & $g
      check chipRestProblems(p, g, strip[mode], sheet).len == 0
      check chipRestProblems(p, g, strip[mode], PieInksSheet).len == 0
      for role in PieRole:
        let ink = p.pieInks(role, g).wedge
        echo "  resting chip, ", mode, ", ", role, ": ", ink, " on ", strip[mode], " ",
             formatFloat(inkContrast(ink, strip[mode]), ffDecimal, 2), ":1, ring ",
             formatFloat(inkContrast(ringInk(ink, strip[mode]), strip[mode]), ffDecimal, 2), ":1"
    # Planted: the ground the chip took before (the window's, #f7f6f4 in
    # Light), which is not the fill drawn under it. The check names it.
    let planted = chipRestProblems(ahPalette(dmLight), pgWindow, strip[dmLight], sheet)
    for problem in planted: echo "  planted (the window's ground): ", problem
    check planted.len > 0
    check planted.anyIt("is not the fill" in it)
    # In Dark the strip is the window's colour, so the window's ground would
    # pass there: the planted fault shows in Light alone.
    check chipRestProblems(ahPalette(dmDark), pgWindow, strip[dmDark], sheet).len == 0
    # A planted ink under the floor is caught as well: the strip's error ink
    # taken 40 % toward the strip.
    let weak = mixInk(ahPalette(dmLight).pieInks(prError, pgStrip).wedge, strip[dmLight], 40)
    let weakProblems = chipInkProblems(weak, strip[dmLight], "planted weak ink")
    for problem in weakProblems: echo "  planted (a weak ink): ", problem
    check weakProblems.len > 0
    # GPUI draws its strips on the window's surface, so its chip at rest
    # takes that ground (`GpuiStripPieGround`); the web's is the strip's.
    check ahPalette(dmLight).chipPieGround(false, pgWindow) == pgWindow

  test "an inactive tab's pie holds the floors on the fill composited under it, in each theme":
    # Written out here: an inactive tab is filled with the tertiary-hover
    # surface at 0.25 / 0.7 alpha (`.session-tab`, `session_tabs.styl`),
    # which the compiled sheet writes as 0.357, and the Agent Harbor strips
    # set its opacity to 1 (`.session-tab.ah-tab:not(.active)`), so the fill
    # under its pie is that colour composited over the strip: #d9d7d3 in
    # Light, #292929 in Dark (the light value computed with the code's
    # formula on today's tokens; see below). No pie ground has that colour. The tab's pie keeps the
    # window's inks (`tabPieGround`), and each must hold the 3.3:1 ink floor
    # and its drawn ring 3:1 there (`chipInkProblems`); the margins are
    # printed. The day a fill or an ink change breaks one, the tab needs a
    # ground of its own.
    check "\n.session-tab\n" in SessionTabsSheet
    check "  background-color rgba(colors-ui-surface-primary-tertiary-hover, (0.25 / 0.7))\n" in
      SessionTabsSheet
    check "  .session-tab.ah-tab:not(.active)\n    opacity: 1\n" in AgentHarborSheet
    check InactiveTabFillAlpha == round(0.25 / 0.7, 3)
    # #dddad6 was measured in Chromium on the tokens before dd59a5138; with
    # the current tokens the code's own formula gives #d9d7d3 (computed, not
    # measured in a browser, 2026-12-30).
    check ahPalette(dmLight).inactiveTabFill == "#d9d7d3"
    check ahPalette(dmDark).inactiveTabFill == "#292929"
    for mode in DesignMode:
      let p = ahPalette(mode)
      let fill = p.inactiveTabFill
      for role in PieRole:
        let ink = p.pieInks(role, tabPieGround(false)).wedge
        check chipInkProblems(ink, fill, $mode & " inactive tab " & $role).len == 0
        echo "  inactive tab, ", mode, ", ", role, ": ", ink, " on ", fill, " ",
             formatFloat(inkContrast(ink, fill), ffDecimal, 2), ":1 (margin ",
             formatFloat(inkContrast(ink, fill) - PieInkFloor, ffDecimal, 2), "), ring ",
             formatFloat(inkContrast(ringInk(ink, fill), fill), ffDecimal, 2), ":1 (margin ",
             formatFloat(inkContrast(ringInk(ink, fill), fill) - PieRingFloor, ffDecimal, 2), ")"

  test "a hovered inactive tab's pie takes the inks of the hover fill, in each theme":
    # The fill a hovered tab draws is read off the stylesheet the browser
    # draws (`.session-tab`'s `&:hover` background), so a change of that
    # fill shows here; its colour must be the ground the palette names for
    # a hovered tab (`hoveredTabPieGround`), and every role's ink on it holds
    # the 3.3:1 ink floor (`PieInkFloor`) and its ring 3:1. The window's inks
    # the tab rests in fall under the floor there (the planted fault below).
    let tabRule = SessionTabsSheet.find("\n.session-tab\n")
    check tabRule >= 0
    const HoverAt = "\n  &:hover\n"
    let hoverAt = SessionTabsSheet.find(HoverAt, tabRule)
    let nextRule = SessionTabsSheet.find("\n.", tabRule + 1)
    check hoverAt > tabRule and hoverAt < nextRule
    let blockEnd = SessionTabsSheet.find("\n  &", hoverAt + HoverAt.len)
    let hoverBlock = SessionTabsSheet[hoverAt ..< blockEnd]
    check "\n    background-color colors-ui-surface-primary-secondary-hover\n" in hoverBlock & "\n"
    let sheet = pieStylesheet()
    for role in PieRole:
      var inks: array[DesignMode, string]
      for mode in DesignMode:
        let p = ahPalette(mode)
        let fill = DesignTokenHex[dtColorsUiSurfacePrimarySecondaryHover][mode]
        let g = p.hoveredTabPieGround
        check p.pieGroundColour(g) == fill
        inks[mode] = p.pieInks(role, g).wedge
        check chipInkProblems(inks[mode], fill, $mode & " hovered tab " & $role).len == 0
        echo "  hovered tab, ", mode, ", ", role, ": ", inks[mode], " on ", fill, " ",
             formatFloat(inkContrast(inks[mode], fill), ffDecimal, 2), ":1 (resting ink ",
             formatFloat(inkContrast(p.pieInks(role, tabPieGround(false)).wedge, fill), ffDecimal, 2), ":1)"
      let rule = HoveredTabPieSelector & ".ah-pie-" & $role & "\n" &
        "  --ah-pie-wedge: by-mode(" & inks[dmDark] & ", " & inks[dmLight] & ")\n" &
        "  --ah-pie-edge: by-mode(" & inks[dmDark] & ", " & inks[dmLight] & ")\n"
      check rule in sheet
      check rule in PieInksSheet
    # Planted: the hovered tab left in the window's inks it rests in. The
    # check names Light's error ink on the hover fill.
    let l = ahPalette(dmLight)
    let hoverFill = DesignTokenHex[dtColorsUiSurfacePrimarySecondaryHover][dmLight]
    var planted: seq[string]
    for role in PieRole:
      planted.add chipInkProblems(l.pieInks(role, tabPieGround(false)).wedge, hoverFill,
                                  "planted hovered tab " & $role)
    for problem in planted: echo "  planted (the window's inks): ", problem
    check planted.len > 0
    check planted.anyIt("error" in it and "ink floor" in it)
    # The rule names the ground the tab rests on, and never the active tab
    # (its own fill). Which pies of a hovered initiative tab it reaches is
    # held by the next test, on the drawn tab.
    check HoveredTabPieSelector.endsWith(".ah-pie-on-" & $tabPieGround(false))
    check ":not(.active)" in HoveredTabPieSelector

  test "a hovered initiative tab's own pie takes the hover fill's inks, its popup's pies keep the window's":
    # The pointer over an inactive initiative tab fills it with the hover
    # surface, as it fills a session tab (`.session-tab:hover`), and opens
    # the initiative's progress popup inside the tab, on the window's
    # surface (`PopupPieGround`), whose pies carry the ground class the
    # tab's own pie rests in. Each inactive initiative tab of the bar's
    # `popup` story is drawn hovered, with its popup open, and every pie of
    # the bar is given the ink the committed sheet's winning rule sets for
    # it, in each theme and for every role (`hoveredBarInkProblems`): the
    # tab's own pie must take the hover fill's inks (`hoveredTabPieGround`)
    # and hold the floors on that fill, the popup's pies the window's inks,
    # and every other pie the inks of its ground.
    let r = MockRenderer()
    var problems: seq[string]
    var tabsHovered, popupPies = 0
    # Planted: the rule as it stood when it left initiative tabs out, and the
    # rule reaching every window pie under the hovered tab, the popup's too.
    const LeftOut = ".ah-tab-strip .session-tab.ah-tab:not(.active):not(.ah-initiative-tab):hover " &
                    ".ah-pie-on-window"
    const Descendant = ".ah-tab-strip .session-tab.ah-tab:not(.active):hover .ah-pie-on-window"
    let leftOutSheet = PieInksSheet.replace(HoveredTabPieSelector & ".", LeftOut & ".")
    let descendantSheet = PieInksSheet.replace(HoveredTabPieSelector & ".", Descendant & ".")
    check leftOutSheet != PieInksSheet and descendantSheet != PieInksSheet
    var plantedLeftOut, plantedDescendant: seq[string]
    createRoot proc(done: proc()) =
      let vm = createInitiativeTabsStoryVM("popup")
      vm.stripWidth.val = StripWidthPx
      for tab in vm.tabs:
        if tab.kind != stkInitiative or tab.active: continue
        # What the tab's `mouseenter` does: its popup opens.
        vm.popupId.val = tab.id
        let view = renderAgentHarborInitiativeTabBar[MockRenderer, MockNode](r, vm)
        var hovered: MockNode
        for t in view.byClass("ah-initiative-tab"):
          for ch in t.children:
            if ch.hasClass("ah-initiative-popup"): hovered = t
        # A tab the bar hides behind its `+N` chip is not drawn to be hovered.
        if hovered.isNil: continue
        inc tabsHovered
        let at = "hovered initiative tab " & tab.title
        popupPies += hovered.byClass("ah-initiative-popup")[0].byClass("ah-pie").len
        problems.add hoveredBarInkProblems(view, hovered, PieInksSheet, at)
        plantedLeftOut.add hoveredBarInkProblems(view, hovered, leftOutSheet, at)
        plantedDescendant.add hoveredBarInkProblems(view, hovered, descendantSheet, at)
      vm.popupId.val = ""
      vm.dispose()
      done()
    for p in problems: echo "  ", p
    check problems.len == 0
    # Tabs were hovered and their popups drew pies: a story that lost its
    # inactive initiative tabs cannot pass by hovering none.
    echo "  initiative tabs hovered: ", tabsHovered, ", popup pies: ", popupPies
    check tabsHovered > 0
    check popupPies > 0
    # The old rule leaves the hovered tab's pie in the window's inks: Light's
    # error ink falls under the ink floor on the hover fill.
    echo "  planted (initiative tabs left out): ", plantedLeftOut.len, " problems"
    for p in plantedLeftOut.filterIt("ink floor" in it): echo "    ", p
    check plantedLeftOut.anyIt("light" in it and "error" in it and "ink floor" in it)
    # A descendant rule gives the popup's pies the hover fill's inks.
    echo "  planted (descendant selector): ", plantedDescendant.len, " problems, the first:"
    for p in plantedDescendant[0 ..< min(3, plantedDescendant.len)]: echo "    ", p
    check plantedDescendant.anyIt("popup pie" in it)
    check plantedDescendant.allIt("tab's own pie" notin it)

  test "a hovered chip's pie takes the inks of the hover fill, in each theme":
    # The fill a hovered chip whose menu is closed draws is read off the
    # stylesheet the browser draws (`.ah-tab-strip .ah-tab-overflow-count:hover`),
    # so a change of that fill shows here; its colour must be the ground the
    # palette names for a hovered chip (`hoveredChipPieGround`), and every
    # role's ink on it holds the 3.3:1 ink floor (`PieInkFloor`), where the
    # strip's error ink falls to 3.21:1 on Light's hover fill.
    const HoverRule = "\n.ah-tab-strip .ah-tab-overflow-count:hover,\n"
    let hoverAt = AgentHarborSheet.find(HoverRule)
    check hoverAt >= 0
    const HoverFill = "\n  background-color: "
    let fillAt = AgentHarborSheet.find(HoverFill, hoverAt + 1)
    check fillAt > hoverAt and fillAt < AgentHarborSheet.find("\n\n", hoverAt + 1)
    let tokenAt = fillAt + HoverFill.len
    check AgentHarborSheet[tokenAt ..< AgentHarborSheet.find('\n', tokenAt)] ==
      "colors-ui-surface-primary-secondary-hover !important"
    let sheet = pieStylesheet()
    for role in PieRole:
      var inks: array[DesignMode, string]
      for mode in DesignMode:
        let p = ahPalette(mode)
        let fill = DesignTokenHex[dtColorsUiSurfacePrimarySecondaryHover][mode]
        let g = p.hoveredChipPieGround
        check p.pieGroundColour(g) == fill
        inks[mode] = p.pieInks(role, g).wedge
        check chipInkProblems(inks[mode], fill, $mode & " hovered chip " & $role).len == 0
        echo "  hovered chip, ", mode, ", ", role, ": ", inks[mode], " on ", fill, " ",
             formatFloat(inkContrast(inks[mode], fill), ffDecimal, 2), ":1 (resting ink ",
             formatFloat(inkContrast(p.pieInks(role, pgStrip).wedge, fill), ffDecimal, 2), ":1)"
      let rule = HoveredChipPieSelector & ".ah-pie-" & $role & "\n" &
        "  --ah-pie-wedge: by-mode(" & inks[dmDark] & ", " & inks[dmLight] & ")\n" &
        "  --ah-pie-edge: by-mode(" & inks[dmDark] & ", " & inks[dmLight] & ")\n"
      check rule in sheet
      check rule in PieInksSheet
    # The rule names the ground the chip rests on, so it overrides that
    # ground's inks only under the pointer, and never the open chip's.
    check HoveredChipPieSelector.endsWith(".ah-pie-on-" & $ahPalette(dmLight).chipPieGround(false))
    check OpenChipPieGround notin HoveredChipPieSelector

  test "a recomputed pie is a mismatch":
    var fleet: seq[string]
    let r = MockRenderer()
    createRoot proc(done: proc()) =
      let vm = createFleetStoryVM("snapshot")
      let row = vm.rows[0]
      # A site that recomputes its pie from the category with a made-up
      # plan, rather than reading the row's: role kept, share invented.
      let wrong = pieOf(row.category, 1, 2)
      let host = r.createElement("div")
      r.appendChild(host, pieIndicator[MockRenderer, MockNode](r, wrong, pgPanel, PieLinePx))
      fleet = pieProblems(host, row.pie, $pgPanel, "planted")
      # And one on the wrong ground.
      let other = r.createElement("div")
      r.appendChild(other, pieIndicator[MockRenderer, MockNode](r, row.pie, pgMenu, PieLinePx))
      fleet.add pieProblems(other, row.pie, $pgPanel, "planted ground")
      vm.dispose()
      done()
    check fleet.len >= 2
    check saysShare("3/19") and saysShare("needs input, 16%")
    check not saysShare("main/feature-2") and not saysShare("needs input")
