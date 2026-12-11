## The progress pie's inks and its web spelling: `agent_harbor_palette`'s
## `pieInks` on every ground a pie sits on, in both colour modes, against the
## pie's contrast floors; the web stylesheet that carries those inks, held
## equal to what the palette resolves; the pie's shape (a ring in the role's
## ink, the wedge filled inside it in the same ink, the rest the ground) and
## its geometry at native size; the wedge's stop and gradient spellings
## every front end shares; the web view's classes; the story's data; and
## the two pies no viewmodel carries, which every host reads from one place:
## a `+N` chip's (`agent_harbor_words.chipPie`) and CodeTracer's own agent
## tab's (`headless_app/session_tabs.pieOf`), their roles, shapes and words.
##
## The rules (the ink, the wedge's and the edge's, 3.3:1 on the ground, WCAG
## 2.2 SC 1.4.11's 3:1, https://www.w3.org/TR/WCAG22/#non-text-contrast,
## with a margin for the antialiased edge; two roles' inks CIEDE2000 20
## apart; warning and error 1.3:1 apart in luminance; ended a grey of chroma
## 12 or less) are measured here with this file's own WCAG contrast measure
## and the stated thresholds, not the palette's constants, so a wrong formula
## or a moved constant in the palette cannot pass its own check.
##
## The production shells' own grounds join them: the fills the GPUI window
## and the terminal draw their session tabs on (the tab of CodeTracer's own
## agent among them), read from the shells' own declarations (GPUI's
## `chrome.WindowChrome`, the terminal's `roles.RoleSpecs`), and the panel
## and hover fill the web's caption indicator sits on. The shells' grounds
## are checked on the C lane only: GPUI and the terminal are native front
## ends, and their declarations are not compiled for JavaScript.
##
## No mocks: the palette, the stylesheet and the story data are the
## production ones; nothing is drawn (the wedge's pixels are counted from the
## pie's own geometry, `pieWedgeInsetPx`, by supersampling).
##
## The other words and pies every host takes from `agent_harbor_words` are
## held here too, in plain values, to what their doc comments promise; each
## host's own suite compares what it draws against them, so it cannot catch
## a wrong one: a recording button's state suffix (`2 …`, `3 ✕`, `4 ?`);
## what a recording switcher's `+N` hides (a failed recording is a failure,
## a missing one a warning) and says of it (`failed to load`, `missing`, for
## a process as for a recording); what the initiative bar's `+N` hides (a
## blocked initiative is a failure); the pie an initiative's popup draws
## (its own tab's, never a session tab's of the same id); and a milestone's
## meta line split around its failing count, each part once.

import std/[algorithm, math, options, sequtils, strutils, tables, unittest]
import isonim/testing/mock_dom
import ../../../styles/agent_harbor_palette
import ../../views/isonim_agent_harbor_pie_view
from ../../views/agent_harbor_words import HiddenSummary, HiddenSeverity,
  hiddenSummary, hiddenSessions, chipTitle, chipPie, initiativeTooltip,
  stateSuffix, hiddenRecordings, hiddenBarTabs, popupPie, milestoneMetaParts
from nim_agents_isonim_viewmodels/agent_harbor/initiatives_vm import InitiativeRow
from nim_agents_isonim_viewmodels/agent_harbor/initiative_tabs_vm import StripTab,
  StripTabKind
from nim_agents_isonim_viewmodels/agent_harbor/initiative_progress_vm import MilestoneLine
from nim_agents_isonim_viewmodels/agent_harbor/recording_switcher import RecordingState
from nim_agents_isonim_viewmodels/agent_harbor/session_items import SessionItem
from nim_agents_isonim_viewmodels/agent_harbor/progress_pie import progressPie,
  ProgressUnit, ProgressUnknownWords
from ../../store/types import AgentServiceLifecycle
from headless_app/session_tabs import SessionTabAgent, agentStateText,
  pieRoleOf, pieOf, tabLabelOf, agentTooltipText

when not defined(js):
  from ../../../gpui/chrome import nil
  from ../../../tui/app/theme/roles import nil

const PieInksSheet = staticRead("../../../styles/components/agent_harbor_pie_inks.styl")
const PieSheet = staticRead("../../../styles/components/agent_harbor_pie.styl")

proc luminance(hex: string): float =
  ## WCAG 2 relative luminance (https://www.w3.org/TR/WCAG22/#dfn-relative-luminance).
  for i, weight in [0.2126, 0.7152, 0.0722]:
    let v = parseHexInt(hex[1 + 2 * i .. 2 + 2 * i]).float / 255.0
    result += weight * (if v <= 0.04045: v / 12.92 else: pow((v + 0.055) / 1.055, 2.4))

proc ratio(a, b: string): float =
  let (x, y) = (luminance(a), luminance(b))
  (max(x, y) + 0.05) / (min(x, y) + 0.05)

suite "the pie's inks hold the floors":
  test "on every ground, in both modes, for every role":
    var checked = 0
    for mode in [dmDark, dmLight]:
      let p = ahPalette(mode)
      for ground in PieGround:
        let g = p.pieGroundColour(ground)
        for role in PieRole:
          let inks = p.pieInks(role, ground)
          let at = $mode & " " & $ground & " " & $role
          checkpoint at & ": " & $inks
          check inks.ground == g
          # One ink: the wedge is the edge's full ink, never a mix of it.
          check inks.edge == inks.wedge
          check inks.wedge == p.roleInks(g)[role]
          check ratio(inks.wedge, g) >= 3.3
          check ratio(inks.edge, g) >= 3.3
          inc checked
    check checked == 2 * (ord(high(PieGround)) + 1) * (ord(high(PieRole)) + 1)

  test "a role's own ink is kept wherever it meets every rule":
    # Against the roles resolved before it (`PieRoleOrder`): 3.3:1 on the
    # ground, 20 from their inks, error 1.3:1 from warning, ended a grey. A
    # role that later gave way to the next one (`gaveWay`) is the exception,
    # checked below.
    for mode in [dmDark, dmLight]:
      let p = ahPalette(mode)
      for ground in PieGround:
        let g = p.pieGroundColour(ground)
        let report = p.roleInkReport(g)
        var earlier: seq[PieRole]
        for role in PieRoleOrder:
          let own = p.roleInk(role)
          var meets = ratio(own, g) >= 3.3
          for other in earlier:
            if deltaE2000(own, p.pieInks(other, ground).wedge) < 20.0: meets = false
          if role == prError and ratio(own, p.pieInks(prWarning, ground).wedge) < 1.3:
            meets = false
          if role == prEnded and inkChroma(own) > 12.0: meets = false
          checkpoint $mode & " " & $ground & " " & $role
          if role in report.gaveWay: check p.pieInks(role, ground).wedge != own
          elif meets: check p.pieInks(role, ground).wedge == own
          else: check p.pieInks(role, ground).wedge != own
          earlier.add role

  test "the roles keep the status marks' colours on the panel in Dark":
    let p = ahPalette(dmDark)
    check p.pieInks(prWarning, pgPanel).wedge == p.iconWarning
    check p.pieInks(prSuccess, pgPanel).wedge == p.iconSuccess
    check p.pieInks(prInfo, pgPanel).wedge == p.iconInfo
    check p.pieInks(prIdle, pgPanel).wedge == p.iconDefault
    check p.pieInks(prEnded, pgPanel).wedge == p.endedMark
    # Error but: Dark's warning and error marks are 1.12:1 apart in
    # luminance, so error is moved to 1.3:1.
    check ratio(p.iconWarning, p.iconError) < 1.3
    check p.pieInks(prError, pgPanel).wedge != p.iconError
    check ratio(p.pieInks(prError, pgPanel).wedge, p.iconWarning) >= 1.3

  test "Light's warning keeps its own ink on the active tab, where it holds 3.3:1":
    # Light's warning icon (orange/800) holds 3.3:1 on the active tab's
    # tertiary surface (#d9d6d1), so no ground darkens it.
    let p = ahPalette(dmLight)
    check ratio(p.iconWarning, p.activeTab) >= 3.3
    let inks = p.pieInks(prWarning, pgActiveTab)
    check inks.wedge == p.iconWarning
    check ratio(inks.wedge, p.activeTab) >= 3.3

  test "a warning under 3.3:1 on its ground is darkened to hold it":
    # Which grounds need it is the tokens' business: Light's active tab did
    # until 59049b9af lightened it (#c8c2b5 -> #d9d6d1) and
    # darkened the warning (#9a3412), and on the design system's own grounds
    # none does now. So the rule is held on every real ground, and its
    # darkening branch on a mid grey the warning does not hold 3.3:1 on — a
    # ground the pie must still handle the day a token moves back.
    for mode in [dmDark, dmLight]:
      let p = ahPalette(mode)
      for ground in PieGround:
        let g = p.pieGroundColour(ground)
        checkpoint $mode & " " & $ground
        check ratio(p.pieInks(prWarning, ground).wedge, g) >= 3.3
    let p = ahPalette(dmLight)
    const MidGrey = "#a0a0a0"
    check ratio(p.iconWarning, MidGrey) < 3.3
    let inks = p.pieInks(prWarning, MidGrey)
    check inks.wedge != p.iconWarning
    check ratio(inks.wedge, MidGrey) >= 3.3

  test "the band ground: Dark's hover surface, Light's card":
    # The Initiatives panel's banded rows (`agent_harbor.styl`,
    # `.ah-initiative-row:nth-child(even)`): `by-mode(surface/primary/
    # secondary-hover, surface/base/card)`, from the design tokens.
    let d = ahPalette(dmDark)
    let l = ahPalette(dmLight)
    check d.pieGroundColour(pgBand) ==
      DesignTokenHex[dtColorsUiSurfacePrimarySecondaryHover][dmDark]
    check d.pieGroundColour(pgBand) == "#333333"
    check d.pieGroundColour(pgBand) == d.hover
    check l.pieGroundColour(pgBand) ==
      DesignTokenHex[dtColorsUiSurfaceBaseCard][dmLight]
    check l.pieGroundColour(pgBand) == l.pieGroundColour(pgMenu)
    # In Dark it is a ground no other has; in Light it is the menu's, so it
    # takes the menu's inks.
    for other in PieGround:
      if other != pgBand:
        check d.pieGroundColour(other) != d.pieGroundColour(pgBand)
    for role in PieRole:
      check l.pieInks(role, pgBand).wedge == l.pieInks(role, pgMenu).wedge
    # The inks on it, both modes (the every-ground tests hold them to the
    # floors; these lines say what they are).
    for p in [d, l]:
      let g = p.pieGroundColour(pgBand)
      var line = ""
      for role in PieRole:
        let ink = p.pieInks(role, pgBand).wedge
        line.add " " & $role & " " & ink & " " & formatFloat(ratio(ink, g), ffDecimal, 2) & ":1"
      echo "    ", p.mode, " band ", g, ":", line
    # The story shows it: a band of its own in Dark; in Light the card is
    # the window's colour (#f7f6f4), so the band is the window's band, titled
    # with every ground of that colour.
    check bandShown(pgBand, dmDark)
    check not bandShown(pgBand, dmLight)
    check l.pieGroundColour(pgBand) == l.pieGroundColour(pgWindow)
    check bandOf(pgBand, dmDark).grounds == @[pgBand]
    check bandOf(pgBand, dmLight).grounds == @[pgWindow, pgMenu, pgBand]
    check bandOf(pgBand, dmLight).bandTitle == "Window / Menu / Band"

  test "a mix is per sRGB channel, rounded":
    check mixInk("#000000", "#ffffff", 50) == "#808080"
    check mixInk("#102030", "#102030", 55) == "#102030"
    check mixInk("#ff0000", "#0000ff", 0) == "#ff0000"
    check mixInk("#ff0000", "#0000ff", 100) == "#0000ff"

proc holdsTheFloors(p: AhPalette; ground, at: string): int =
  ## Every contrast rule for the role inks on one ground (`#rrggbb`), measured
  ## here: each ink 3.3:1 on it; any two inks CIEDE2000 20 apart; warning
  ## and error 1.3:1 apart; ended a grey (chroma 12 or less) apart from idle
  ## by lightness. Returns the number of inks checked.
  let report = p.roleInkReport(ground)
  checkpoint at & " " & ground & ": " & $report.inks
  check report.shortOf.len == 0
  check report.unmet.len == 0
  for a in PieRole:
    let ink = p.pieInks(a, ground)
    check ink.ground == ground and ink.edge == ink.wedge
    check ratio(ink.wedge, ground) >= 3.3
    inc result
    for b in PieRole:
      if ord(b) > ord(a):
        check deltaE2000(ink.wedge, p.pieInks(b, ground).wedge) >= 20.0
  check ratio(report.inks[prWarning], report.inks[prError]) >= 1.3
  check inkChroma(report.inks[prEnded]) <= 12.0
  check abs(inkLab(report.inks[prIdle])[0] - inkLab(report.inks[prEnded])[0]) >
    max(inkChroma(report.inks[prIdle]), inkChroma(report.inks[prEnded]))

suite "the production shells' tab grounds hold the floors":
  test "the web's caption indicator: the panel, and the hover fill":
    var checked = 0
    for mode in [dmDark, dmLight]:
      let p = ahPalette(mode)
      check CaptionPieGround == pgPanel
      # The hover fill is the list hover surface (`LIST_HOVER_BG`).
      check p.pieGroundColour(p.hoveredCaptionPieGround) ==
        DesignTokenHex[dtColorsUiSurfacePrimarySecondaryHover][mode]
      for ground in [CaptionPieGround, p.hoveredCaptionPieGround]:
        checked += p.holdsTheFloors(p.pieGroundColour(ground), $mode & " caption " & $ground)
        var line = ""
        let g = p.pieGroundColour(ground)
        for role in PieRole:
          let ink = p.pieInks(role, ground).wedge
          line.add " " & $role & " " & formatFloat(ratio(ink, g), ffDecimal, 2)
        echo "    ", mode, " caption on ", g, ":", line
    check checked == 2 * 2 * (ord(high(PieRole)) + 1)

  test "the sheet gives a hovered caption's pie the hover fill's inks":
    let d = ahPalette(dmDark)
    let l = ahPalette(dmLight)
    for role in PieRole:
      let rule = "\n" & HoveredCaptionPieSelector & ".ah-pie-" & $role & "\n" &
        "  --ah-pie-wedge: by-mode(" & d.pieInks(role, d.hoveredCaptionPieGround).wedge &
        ", " & l.pieInks(role, l.hoveredCaptionPieGround).wedge & ")\n"
      check rule in PieInksSheet
    # On Light's hover fill the panel's resting inks fall under the floor
    # for some role, so the hovered rule is needed, not decoration.
    var under = 0
    let hover = l.pieGroundColour(l.hoveredCaptionPieGround)
    for role in PieRole:
      if ratio(l.pieInks(role, CaptionPieGround).wedge, hover) < 3.3: inc under
    echo "    Light: ", under, " resting panel inks under 3.3:1 on the hover fill ", hover

  when not defined(js):
    test "GPUI's session tabs: the strip's ground and the active tab's":
      # The window's chrome is the Dark theme's (`WindowChrome`).
      let p = ahPalette(dmDark)
      let grounds = [chrome.chromeOf(chrome.crTabStripBackground),
                     chrome.chromeOf(chrome.crTabActiveBackground)]
      check grounds[0] != grounds[1]
      var checked = 0
      for g in grounds:
        checked += p.holdsTheFloors(g, "GPUI tab")
        var line = ""
        for role in PieRole:
          line.add " " & $role & " " & formatFloat(ratio(p.pieInks(role, g).wedge, g), ffDecimal, 2)
        echo "    GPUI tab on ", g, ":", line
      check checked == 2 * (ord(high(PieRole)) + 1)

    test "the terminal's session tabs, in both modes":
      var checked = 0
      for mode in [dmDark, dmLight]:
        let p = ahPalette(mode)
        for role in [roles.srTabActive, roles.srSessionTab]:
          let g = roles.tokenHex(roles.spec(role).bg, mode)
          checked += p.holdsTheFloors(g, $mode & " terminal " & $role)
          var line = ""
          for r in PieRole:
            line.add " " & $r & " " & formatFloat(ratio(p.pieInks(r, g).wedge, g), ffDecimal, 2)
          echo "    ", mode, " terminal ", role, " on ", g, ":", line
      check checked == 2 * 2 * (ord(high(PieRole)) + 1)

suite "two roles are told apart on every ground":
  test "the CIEDE2000 formula reproduces Sharma's published test pairs":
    # Sharma, Wu and Dalal (2005), Table 1, pairs 1, 7 and 17.
    check abs(deltaE2000Lab([50.0, 2.6772, -79.7751], [50.0, 0.0, -82.7485]) - 2.0425) < 1e-4
    check abs(deltaE2000Lab([50.0, 0.0, 0.0], [50.0, -1.0, 2.0]) - 2.3669) < 1e-4
    check abs(deltaE2000Lab([50.0, 2.5, 0.0], [73.0, 25.0, -18.0]) - 27.1492) < 1e-4

  test "every pair, idle and ended among them: CIEDE2000 20, every ink 3.3:1":
    # No luminance alternative and no exemption: two warm hues 1.5:1 apart
    # read alike at 10-12 px, and the terminal has no shape to add. Every
    # ink rule holds on every ground at this tree (`shortOf` and `unmet` are
    # empty); were a soft one not to, its best value would be what this
    # holds.
    for mode in [dmDark, dmLight]:
      let p = ahPalette(mode)
      var worst = (Inf, "")
      for ground in PieGround:
        let g = p.pieGroundColour(ground)
        check p.roleInkReport(g).shortOf.len == 0
        check p.roleInkReport(g).unmet.len == 0
        for a in PieRole:
          check ratio(p.pieInks(a, ground).wedge, g) >= 3.3
          for b in PieRole:
            if ord(b) <= ord(a): continue
            let (x, y) = (p.pieInks(a, ground).wedge, p.pieInks(b, ground).wedge)
            let de = deltaE2000(x, y)
            checkpoint $mode & " " & $ground & " " & $a & "/" & $b & ": dE " & $de
            check de >= 20.0
            if de < worst[0]:
              worst = (de, $ground & " " & $a & "/" & $b & " dE " &
                formatFloat(de, ffDecimal, 1) & ", " & formatFloat(ratio(x, y), ffDecimal, 2) & ":1")
      echo "    ", mode, ": nearest pair ", worst[1]

  test "warning and error differ in luminance too: 1.3:1 on every ground":
    for mode in [dmDark, dmLight]:
      let p = ahPalette(mode)
      for ground in PieGround:
        checkpoint $mode & " " & $ground
        check ratio(p.pieInks(prWarning, ground).wedge, p.pieInks(prError, ground).wedge) >= 1.3

  test "ended is a neutral grey, apart from idle by lightness":
    for mode in [dmDark, dmLight]:
      let p = ahPalette(mode)
      for ground in PieGround:
        let inks = p.roleInks(p.pieGroundColour(ground))
        checkpoint $mode & " " & $ground & ": ended " & inks[prEnded]
        check inkChroma(inks[prEnded]) <= 12.0
        check deltaE2000(inks[prIdle], inks[prEnded]) >= 20.0
        # Apart by lightness: their L* differ by more than their chroma.
        check abs(inkLab(inks[prIdle])[0] - inkLab(inks[prEnded])[0]) >
          max(inkChroma(inks[prIdle]), inkChroma(inks[prEnded]))

  test "Light's idle and ended: idle keeps its ink and ended moves, on every ground":
    # Light's darkest ground is the tertiary surface (#d9d6d1): a grey that
    # holds 3.3:1 there still stands 20 from idle, so no ground makes idle
    # give way; ended moves to the lighter grey everywhere.
    let p = ahPalette(dmLight)
    check deltaE2000(p.iconDefault, p.endedMark) < 20.0
    for ground in PieGround:
      let g = p.pieGroundColour(ground)
      let inks = p.roleInks(g)
      checkpoint $ground
      check p.roleInkReport(g).gaveWay.len == 0
      check inks[prIdle] == p.iconDefault
      check inks[prEnded] != p.endedMark
      check inkLab(inks[prEnded])[0] > inkLab(inks[prIdle])[0]
    # The give-way branch, on the ground that needed it before: there idle
    # cannot keep its ink and stand 20 from ended, so idle gives way, and
    # the two that result are apart and both hold 3.3:1. (Which of the two
    # is the lighter is no longer fixed: ended's own mark is near-black
    # since 59049b9af, a token question open with the design system's owner
    # in metacraft-labs/codetracer-design-system#15.)
    const OldLightActiveTab = "#c8c2b5"
    let inks = p.roleInks(OldLightActiveTab)
    check p.roleInkReport(OldLightActiveTab).gaveWay == @[prIdle]
    check inks[prIdle] != p.iconDefault
    check deltaE2000(inks[prIdle], inks[prEnded]) >= 20.0
    check ratio(inks[prIdle], OldLightActiveTab) >= 3.3
    check ratio(inks[prEnded], OldLightActiveTab) >= 3.3

  test "Light's error gives way to its warning on the active tab":
    let p = ahPalette(dmLight)
    # The design system's own warning and error are too near (CIEDE2000
    # about 14, 1.36:1); 1.51:1 apart after the 3:1 darkening was the
    # review's "reads alike".
    check not rolesApart(p.iconWarning, p.iconError)
    for ground in [pgActiveTab, pgSelectedRow]:
      let inks = p.roleInks(p.pieGroundColour(ground))
      check deltaE2000(inks[prWarning], inks[prError]) >= 20.0
      check ratio(inks[prError], p.pieGroundColour(ground)) >= 3.3
      check ratio(inks[prWarning], inks[prError]) >= 1.3

suite "the pie's shapes":
  test "every role is a ring with its wedge inside; unknown outranks the role":
    for state in PieStoryStates:
      check pieShapeOf(pieOf(state, 0, 0)) == psUnknown
      for done in PieStoryDone:
        check pieShapeOf(pieOf(state, done, PieStoryTotal)) == psRing

  test "the web draws 0 % and unknown differently":
    let r = MockRenderer()
    for state in [saRunning, saIdle, saEnded]:
      let zero = pieIndicator[MockRenderer, MockNode](r, pieOf(state, 0, 50), pgPanel)
      let unknown = pieIndicator[MockRenderer, MockNode](r, pieOf(state, 0, 0), pgPanel)
      check zero.attributes["class"] != unknown.attributes["class"]
      check "ah-pie-unknown" in unknown.attributes["class"]
      check unknown.children.len == 1
      check unknown.children[0].attributes["class"] == "ah-pie-dot"
      check zero.children.len == 0
      check zero.attributes["aria-label"] != unknown.attributes["aria-label"]
    check "ah-pie-ring" in pieIndicator[MockRenderer, MockNode](
      r, pieOf(saEnded, 50, 50), pgPanel).attributes["class"]

  test "the web leaves the rest of every pie as the ground, inside a gap":
    # Every role at every share is a ring: the class that paints the wedge on
    # the content box (inset by the padding past the ring and the gap), and
    # the gradient's rest transparent, so a 0 % pie inside its ring is the
    # ground and nothing else. No rest ink is written for any role.
    let r = MockRenderer()
    for state in PieStoryStates:
      for done in PieStoryDone:
        let pie = pieOf(state, done, PieStoryTotal)
        let n = pieIndicator[MockRenderer, MockNode](r, pie, pgPanel)
        checkpoint $state & " " & $done
        check "ah-pie-ring" in n.attributes["class"]
        check n.children.len == 0
        check "padding: 0.125rem;" in n.attributes["style"]
    check ".ah-pie\n" in PieSheet
    let rule = PieSheet[PieSheet.find(".ah-pie\n") ..< PieSheet.find("\n\n", PieSheet.find(".ah-pie\n"))]
    check "  background: conic-gradient(var(--ah-pie-wedge) 0 var(--ah-pie-p), " &
      "transparent var(--ah-pie-p) 100%)\n" in rule & "\n"
    # After the shorthand, which would reset it to the border box.
    check rule.find("  background-clip: content-box") > rule.find("  background: ")
    check "--ah-pie-rest" notin PieInksSheet
    check "--ah-pie-rest" notin PieSheet

  test "GPUI's gradient leaves the rest as the ground":
    # The spelling GPUI paints (`pieConicGradient`): the rest stop is the
    # ground itself on every ground, in both modes.
    for mode in [dmDark, dmLight]:
      let p = ahPalette(mode)
      for ground in PieGround:
        for role in PieRole:
          let inks = p.pieInks(role, ground)
          checkpoint $mode & " " & $ground & " " & $role
          check inks.pieConicGradient(pieOf(saRunning, 0, 50)) ==
            "conic-gradient(" & inks.wedge & " 0 0%, " & p.pieGroundColour(ground) & " 0% 100%)"

  test "the web's bands carry the title of each mode":
    let r = MockRenderer()
    let story = renderAgentHarborPieStory[MockRenderer, MockNode](r, "every-state")
    var titles: seq[(string, string, string)]
    for band in story.children:
      if "ah-pie-band " notin band.attributes.getOrDefault("class") & " ": continue
      if not band.attributes.hasKey("data-ah-pie-ground"): continue
      var dark, light = ""
      for c in band.children:
        let cls = c.attributes.getOrDefault("class")
        if "ah-pie-title-dark" in cls: dark = c.children[0].text
        if "ah-pie-title-light" in cls: light = c.children[0].text
      titles.add (band.attributes["data-ah-pie-ground"], dark, light)
    check titles.len == 7
    check ("active-tab", "Active tab / Selected row", "Active tab / Selected row") in titles
    check ("selected-row", "Active tab / Selected row", "Active tab / Selected row") in titles
    check ("window", "Window / Strip", "Window / Menu / Band") in titles
    check ("menu", "Menu", "Window / Menu / Band") in titles
    check ("band", "Band", "Window / Menu / Band") in titles
    check ("strip", "Window / Strip", "Strip") in titles
    # The selected row has the active tab's colour in both modes (#3c3c3c,
    # #d9d6d1), so its band is never shown; Light's menu and band are the
    # window's colour, so theirs is shown in Dark only.
    check ".ah-pie-band-selected-row\n  background: by-mode(#3c3c3c, #d9d6d1)\n" in PieInksSheet
    check ".ah-pie-band-selected-row\n  background: by-mode(#3c3c3c, #d9d6d1)\n  color: by-mode(#b4b4b4, #5b5955)\n  display: by-mode(none, none)\n" in PieInksSheet
    check ".ah-pie-band-band\n  background: by-mode(#333333, #f7f6f4)\n  color: by-mode(#b4b4b4, #5b5955)\n  display: by-mode(block, none)\n" in PieInksSheet
    # The strip is the window's colour in Dark and the canvas (#e4e2df) in
    # Light, so its band is shown in Light only.
    check ".ah-pie-band-strip\n  background: by-mode(#1b1b1b, #e4e2df)\n  color: by-mode(#b4b4b4, #5b5955)\n  display: by-mode(none, block)\n" in PieInksSheet
    # A mode's title for a ground names every ground that has the SAME
    # colour in that mode, in order: one band stands for all of them. Which
    # grounds coincide is the design system's to decide (in Dark the active
    # tab and the selected row; since 59049b9af also in Light,
    # where the menu is the window's colour as well), so the expectation is
    # derived from the palette here rather than written down, and the
    # wording from the band names the story shows.
    const Word: array[PieGround, string] =
      ["Window", "Panel", "Active tab", "Selected row", "Menu", "Band", "Strip"]
    proc expectedTitle(mode: DesignMode; ground: PieGround): string =
      let p = ahPalette(mode)
      for g in PieGround:
        if p.pieGroundColour(g) == p.pieGroundColour(ground):
          if result.len > 0: result.add " / "
          result.add Word[g]
    for ground in PieGround:
      check ($ground, expectedTitle(dmDark, ground),
             expectedTitle(dmLight, ground)) in titles

  test "the unknown dot is well short of the wedge's disc":
    # At native size (12 px): the dot a quarter (3 px), the wedge's disc
    # 8 px, so a whole pie and an unknown one never read alike.
    let dot = 12.0 * PieDotFraction
    let inner = float(12 - 2 * pieWedgeInsetPx(12))
    check dot <= 3.0
    check inner >= 8.0
    check dot * 2.0 < inner

  test "the ring, the gap and the wedge's disc on whole pixels":
    # 1 px of ring; 1 px of ground from 12 px up, none under it.
    check PieEdgePx == 1
    check [pieRingGapPx(9), pieRingGapPx(10), pieRingGapPx(11)] == [0, 0, 0]
    check [pieRingGapPx(12), pieRingGapPx(16), pieRingGapPx(24)] == [1, 1, 2]
    check pieWedgeInsetPx(12) == 2
    check pieWedgeInsetPx(10) == 1

  test "a 16 % wedge reads at native size: at least 6 whole pixels of ink":
    # The wedge's own geometry, sampled 16 x 16 per pixel: a pixel counts
    # when the wedge covers 90 % of it (the capture test's full-ink pixel).
    # At the pie's native sizes (10 px in tabs and menus, 12 px on lines,
    # 16 px on the caption) a 16 % share is at least `WedgePixels` such pixels; with the
    # 1 px gap kept at 10 px it would be 3.
    const WedgePixels = 6
    proc wholePixels(sizePx: int; share: float): int =
      let c = sizePx.float / 2.0
      let radius = c - pieWedgeInsetPx(sizePx).float
      for py in 0 ..< sizePx:
        for px in 0 ..< sizePx:
          var inside = 0
          for sy in 0 ..< 16:
            for sx in 0 ..< 16:
              let x = px.float + (sx.float + 0.5) / 16.0 - c
              let y = py.float + (sy.float + 0.5) / 16.0 - c
              if x * x + y * y > radius * radius: continue
              var a = arctan2(x, -y)          # clockwise from twelve o'clock
              if a < 0: a += 2.0 * PI
              if a < share * 2.0 * PI: inc inside
          if inside.float / 256.0 >= 0.9: inc result
    for size in [10, 12, 16]:
      let n = wholePixels(size, 0.16)
      echo "    ", size, " px: a 16 % wedge covers ", n, " whole pixels"
      check n >= WedgePixels
    check wholePixels(12, 0.0) == 0

suite "the story's words are readable":
  test "4.5:1 on every ground, in both modes":
    for mode in [dmDark, dmLight]:
      let p = ahPalette(mode)
      for ground in PieGround:
        let g = p.pieGroundColour(ground)
        checkpoint $mode & " " & $ground
        check ratio(p.readableInk(g), g) >= 4.5
      check ratio(p.readableInk(p.ground), p.ground) >= 4.5

suite "the web carries the palette's inks":
  test "the committed stylesheet is what the palette writes":
    # `nim r tools/stories/emit_pie_inks.nim` rewrites it.
    check PieInksSheet == pieStylesheet()

  test "every ground and role has its rule, and every ground its band":
    let p = ahPalette(dmDark)
    let l = ahPalette(dmLight)
    for ground in PieGround:
      check ("\n.ah-pie-band-" & $ground & "\n") in PieInksSheet
      for role in PieRole:
        let rule = "\n.ah-pie-on-" & $ground & ".ah-pie-" & $role & "\n" &
          "  --ah-pie-wedge: by-mode(" & p.pieInks(role, ground).wedge & ", " &
          l.pieInks(role, ground).wedge & ")\n"
        check rule in PieInksSheet

suite "the wedge's spelling":
  test "the stop: the share as a percentage, 0 with no known progress":
    check pieOf(saRunning, 8, 50).pieStopPercent == "16%"
    check pieOf(saRunning, 1, 8).pieStopPercent == "12.5%"
    check pieOf(saRunning, 50, 50).pieStopPercent == "100%"
    check pieOf(saRunning, 0, 50).pieStopPercent == "0%"
    check pieOf(saRunning, 0, 0).pieStopPercent == "0%"
    check pieOf(saRunning, 1, 3).pieStopPercent == "33.333%"

  test "the gradient: two hard stops at the share, from the top":
    let p = ahPalette(dmDark)
    let inks = p.pieInks(prSuccess, pgPanel)
    check inks.pieConicGradient(pieOf(saRunning, 8, 50)) ==
      "conic-gradient(" & inks.wedge & " 0 16%, " & inks.ground & " 16% 100%)"

  test "the web view names the role, the ground and an unknown share":
    let known = pieOf(saNeedsInput, 8, 50)
    check pieClass(known, pgMenu) == "ah-pie ah-pie-warning ah-pie-on-menu ah-pie-ring"
    check pieClass(pieOf(saIdle, 0, 0), pgPanel) ==
      "ah-pie ah-pie-idle ah-pie-on-panel ah-pie-unknown"
    check pieClass(pieOf(saIdle, 1, 2), pgPanel) ==
      "ah-pie ah-pie-idle ah-pie-on-panel ah-pie-ring"
    check pieStyle(known, 12) ==
      "width: 0.75rem; height: 0.75rem; padding: 0.125rem; --ah-pie-p: 16%;"
    check pieStyle(known, 10) ==
      "width: 0.625rem; height: 0.625rem; padding: 0.0625rem; --ah-pie-p: 16%;"

suite "the story's data":
  test "each distinct ground once per theme, named by every ground it is":
    let dark = pieStoryBands("every-state", dmDark)
    check dark.mapIt(it.ground) == @[pgWindow, pgPanel, pgActiveTab, pgMenu, pgBand]
    # The strip is the window's colour in Dark (#1b1b1b), so the window's
    # band stands for it.
    check dark[0].grounds == @[pgWindow, pgStrip]
    check dark[0].bandTitle == "Window / Strip"
    check dark[2].grounds == @[pgActiveTab, pgSelectedRow]
    check dark[2].bandTitle == "Active tab / Selected row"
    check dark[4].bandTitle == "Band"
    # Light's grounds are the design system's to group: since 59049b9af
    # the menu (and with it the band ground, the card) is the window's
    # colour and the selected row the active tab's, so Light has three
    # bands, and a fourth for the strip (the canvas the web's caption bar
    # is, #e4e2df). The rule, in both modes: every ground is in exactly one
    # band, a band's grounds share one colour, no two bands share a colour,
    # and a ground's band is shown only under its first ground.
    let light = pieStoryBands("every-state", dmLight)
    check light.mapIt(it.ground) == @[pgWindow, pgPanel, pgActiveTab, pgStrip]
    check light[3].bandTitle == "Strip"
    check light[0].grounds == @[pgWindow, pgMenu, pgBand]
    check light[0].bandTitle == "Window / Menu / Band"
    check light[2].grounds == @[pgActiveTab, pgSelectedRow]
    check light[2].bandTitle == "Active tab / Selected row"
    for mode in [dmDark, dmLight]:
      let p = ahPalette(mode)
      var colours: seq[string]
      var covered: seq[PieGround]
      for band in pieStoryBands("every-state", mode):
        colours.add p.pieGroundColour(band.ground)
        check band.grounds[0] == band.ground
        for g in band.grounds:
          check p.pieGroundColour(g) == p.pieGroundColour(band.ground)
          check bandShown(g, mode) == (g == band.ground)
          covered.add g
      check colours.deduplicate.len == colours.len
      check covered.sorted == toSeq(PieGround)
    check not bandShown(pgSelectedRow, dmDark)
    check not bandShown(pgSelectedRow, dmLight)

  test "the rows name the operator's words for each role":
    check pieStoryRows().mapIt(it.word) == @["needs input", "running/working", "queued",
                                            "failed/blocked", "idle", "ended/done"]

  test "every role at each share and unknown, on every ground":
    # Every ground is in a band in both modes: its own, or the band of an
    # earlier ground of its colour (the selected row in both modes, Light's
    # menu and band). The bands come in story order, not the grounds' own.
    for mode in [dmDark, dmLight]:
      let bands = pieStoryBands("every-state", mode)
      var covered: seq[PieGround]
      for band in bands: covered.add band.grounds
      var every: seq[PieGround]
      for ground in PieGround: every.add ground
      check covered.sorted == every
      for band in bands:
        var roles: seq[PieRole]
        for row in band.rows:
          roles.add row.role
          check row.pies.len == PieStoryColumns.len
          for k, share in [0, 16, 50, 84, 100]:
            check row.pies[k].known
            check row.pies[k].percent == share
            check row.pies[k].role == row.role
          check not row.pies[^1].known
          check row.pies[^1].label ==
            attentionWord(PieStoryStates[roles.len - 1]) & ", progress unknown"
        for role in PieRole: check role in roles

  test "the web's grid is the one GPUI and the terminal draw":
    # The stylesheet states the story's columns in rem (px / 16); a width
    # changed on one side only moves every pie (the `pie-first` region).
    proc rem(px: int): string =
      result = formatFloat(px.float / 16.0, ffDecimal, 4)
      result.trimZeros()
      if result.endsWith("."): result.setLen(result.len - 1)
      result.add "rem"
    check (".ah-pie-label\n  width: " & rem(PieStoryLabelPx) & "\n") in PieSheet
    for i, w in PieStoryColumnsPx:
      check (".ah-pie-col-" & $i & "\n  width: " & rem(w) & "\n") in PieSheet
    check "  justify-content: center\n" in PieSheet
    check ("  padding: " & rem(PieStoryInsetPx) & "\n") in PieSheet
    # It fits the brief's 360 px sidebar inside the two 8 px insets.
    var columns = 0
    for w in PieStoryColumnsPx: columns += w
    check PieStoryLabelPx + columns <= 360 - 4 * PieStoryInsetPx

  test "the web centres each head over its column's pies":
    let r = MockRenderer()
    let story = renderAgentHarborPieStory[MockRenderer, MockNode](r, "every-state")
    let head = story.children[0]
    check "ah-pie-head" in head.attributes["class"]
    check head.children.len == 1 + PieStoryColumns.len
    for i, name in PieStoryColumns:
      let c = head.children[1 + i]
      check c.attributes["class"] == pieColumnClass(i)
      check c.children.len == 1
      check c.children[0].attributes["data-ah-pie-head-word"] == name
    # And each pie sits in the same column class, so both are centred on
    # one line.
    let firstRow = story.children[1].children[2]
    for i in 0 ..< PieStoryColumns.len:
      check firstRow.children[1 + i].attributes["class"] == pieColumnClass(i)

  test "an unknown fixture is refused":
    expect ValueError:
      discard pieStoryBands("no-such-fixture", dmDark)

suite "the pie a +N chip draws":
  test "nothing that waits or failed: no pie, as there was no mark":
    check chipPie(hiddenSessions([saRunning, saIdle, saEnded, saQueued]), "tab", "tabs").isNone
    check chipPie(hiddenSummary(0, 0, 0), "tab", "tabs").isNone

  test "the worst hidden state's role, a failure over a wait":
    let waiting = chipPie(hiddenSessions([saRunning, saNeedsInput]), "tab", "tabs")
    check waiting.isSome
    check waiting.get.role == prWarning
    let failed = chipPie(hiddenSessions([saNeedsInput, saFailed, saNeedsInput]), "tab", "tabs")
    check failed.isSome
    check failed.get.role == prError
    # Every severity that draws a pie has a role, and a different one.
    var roles: seq[PieRole]
    for severity in HiddenSeverity:
      let h = HiddenSummary(hidden: 3, waiting: 1, failed: 1, severity: severity)
      let pie = chipPie(h, "tab", "tabs")
      check pie.isSome == (severity != hsNone)
      if pie.isSome: roles.add pie.get.role
    check roles == @[prWarning, prError]

  test "no wedge: the unknown shape, never a 0 % ring":
    for h in [hiddenSummary(1, 0, 4), hiddenSummary(0, 2, 2), hiddenSummary(3, 1, 9)]:
      let pie = chipPie(h, "tab", "tabs").get
      check not pie.known
      check pie.fraction == 0.0
      check pie.done == 0 and pie.total == 0 and pie.percent == 0
      check pieShapeOf(pie) == psUnknown
      check pieStopPercent(pie) == "0%"
    # The web draws it as the unknown pie: the ring and the dot.
    let r = MockRenderer()
    let drawn = pieIndicator[MockRenderer, MockNode](
      r, chipPie(hiddenSummary(1, 1, 3), "tab", "tabs").get, pgActiveTab)
    check "ah-pie-unknown" in drawn.attributes["class"]
    check "ah-pie-error" in drawn.attributes["class"]
    check drawn.children.len == 1

  test "its words are the chip's, not \"progress unknown\"":
    let h = hiddenSessions([saFailed, saNeedsInput, saRunning])
    let pie = chipPie(h, "tab", "tabs").get
    check pie.label == chipTitle(h, "tab", "tabs")
    check pie.label == "3 more tabs, 1 failed, 1 needing input"
    check ProgressUnknownWords notin pie.label
    check chipPie(hiddenSessions([saNeedsInput]), "tab", "tabs").get.label ==
      "1 more tab, 1 needing input"
    let r = MockRenderer()
    check pieIndicator[MockRenderer, MockNode](r, pie, pgMenu).attributes["aria-label"] ==
      pie.label

suite "what a recording button, a +N chip and an initiative's popup say":
  test "a recording button's state: its number alone when ready, a mark when loading, failed, missing":
    check stateSuffix(rsReady) == ""
    check stateSuffix(rsLoading) == " \xE2\x80\xA6"
    check stateSuffix(rsFailed) == " \xE2\x9C\x95"
    check stateSuffix(rsMissing) == " ?"

  test "a recording switcher's +N: a failed recording is a failure, a missing one a warning":
    check hiddenRecordings([rsReady, rsMissing, rsLoading]) ==
      HiddenSummary(hidden: 3, waiting: 1, failed: 0, severity: hsNeedsInput)
    check hiddenRecordings([rsMissing, rsFailed, rsMissing, rsReady]) ==
      HiddenSummary(hidden: 4, waiting: 2, failed: 1, severity: hsFailed)
    check hiddenRecordings([rsReady, rsLoading]).severity == hsNone

  test "a recording's or process's chip: failed to load, missing; a tab's: failed, needing input":
    let h = hiddenRecordings([rsFailed, rsMissing, rsReady])
    check chipTitle(h, "recording", "recordings") ==
      "3 more recordings, 1 failed to load, 1 missing"
    # A multi-process recording's tab: the hosts pass `process`, `processes`.
    check chipTitle(h, "process", "processes") ==
      "3 more processes, 1 failed to load, 1 missing"
    check chipTitle(hiddenRecordings([rsMissing]), "process", "processes") ==
      "1 more process, 1 missing"
    check chipTitle(hiddenSessions([saFailed, saNeedsInput, saRunning]), "tab", "tabs") ==
      "3 more tabs, 1 failed, 1 needing input"

  test "the initiative bar's +N: a blocked initiative or a failed session fails; a wait waits":
    let tabs = @[
      StripTab(kind: stkInitiative, id: "release-3", state: isBlocked),
      StripTab(kind: stkInitiative, id: "docs", state: isNeedsInput),
      StripTab(kind: stkInitiative, id: "infra", state: isWorking),
      StripTab(kind: stkSession, id: "s-1", session: SessionItem(attention: saNeedsInput)),
      StripTab(kind: stkSession, id: "s-2", session: SessionItem(attention: saFailed)),
      StripTab(kind: stkSession, id: "s-3", session: SessionItem(attention: saRunning))]
    check hiddenBarTabs(tabs, [0, 2]) ==
      HiddenSummary(hidden: 2, waiting: 0, failed: 1, severity: hsFailed)
    check hiddenBarTabs(tabs, [1, 2, 3, 5]) ==
      HiddenSummary(hidden: 4, waiting: 2, failed: 0, severity: hsNeedsInput)
    check hiddenBarTabs(tabs, [0, 1, 2, 3, 4, 5]) ==
      HiddenSummary(hidden: 6, waiting: 2, failed: 2, severity: hsFailed)
    check hiddenBarTabs(tabs, [2, 5]).severity == hsNone

  test "an initiative's popup draws its own tab's pie, never a session tab's of the same id":
    let initiativePie = progressPie(prError, "blocked", 3, 19, puMilestones)
    let sessionPie = progressPie(prSuccess, "running", 2, 5, puSteps)
    let tabs = @[StripTab(kind: stkSession, id: "release-3", pie: sessionPie),
                 StripTab(kind: stkInitiative, id: "release-3", state: isBlocked,
                          pie: initiativePie)]
    check popupPie(tabs, "release-3") == some(initiativePie)
    check popupPie([tabs[0]], "release-3").isNone
    check popupPie(tabs, "docs").isNone

suite "the pie of CodeTracer's own agent tab":
  const Roles = [
    (aslDisconnected, prIdle), (aslConnecting, prSuccess), (aslRunning, prSuccess),
    (aslCompleted, prEnded), (aslCancelled, prEnded), (aslError, prError)]

  test "a tab with no agent draws no pie":
    check pieOf(SessionTabAgent()).isNone
    check pieOf(SessionTabAgent(present: false, running: true, lifecycle: aslRunning,
                                completed: 3, total: 4)).isNone

  test "every lifecycle has its role":
    var seen: seq[AgentServiceLifecycle]
    for (lifecycle, role) in Roles:
      checkpoint $lifecycle
      seen.add lifecycle
      check pieRoleOf(lifecycle) == role
      let pie = pieOf(SessionTabAgent(present: true, lifecycle: lifecycle,
                                      completed: 1, total: 2)).get
      check pie.role == role
    check seen.len == ord(high(AgentServiceLifecycle)) + 1

  test "its progress is the milestones, completed of total":
    let pie = pieOf(SessionTabAgent(present: true, running: true, lifecycle: aslRunning,
                                    task: "Port the parser", completed: 13, total: 24)).get
    check pie.known
    check pie.done == 13 and pie.total == 24
    check abs(pie.fraction - 13 / 24) < 1e-9
    check pie.percent == 54
    check pie.label == "working, 13 of 24 milestones, 54%"
    check pieShapeOf(pie) == psRing
    # One milestone of one: the singular, and a whole pie.
    let whole = pieOf(SessionTabAgent(present: true, lifecycle: aslCompleted,
                                      completed: 1, total: 1)).get
    check whole.label == "completed, 1 of 1 milestone, 100%"
    check whole.fraction == 1.0

  test "no milestones declared is unknown progress, never 0 %":
    for (lifecycle, _) in Roles:
      let pie = pieOf(SessionTabAgent(present: true, lifecycle: lifecycle)).get
      check not pie.known
      check pieShapeOf(pie) == psUnknown
      check pie.label == agentStateText(lifecycle) & ", " & ProgressUnknownWords
    check pieOf(SessionTabAgent(present: true, lifecycle: aslRunning, completed: 5,
                                total: 0)).get.label == "working, progress unknown"

  test "the tab's words are its title; its milestones are the pie's and the tooltip's":
    let a = SessionTabAgent(present: true, running: true, lifecycle: aslRunning,
                            task: "Port the parser", completed: 13, total: 24)
    check tabLabelOf("calc") == "calc"
    check "13/24" notin tabLabelOf("calc")
    check "%" notin tabLabelOf("calc")
    check pieOf(a).get.label == "working, 13 of 24 milestones, 54%"
    check agentTooltipText("calc", a).contains("13/24 milestones (54%)")

  test "counts out of range are kept inside the plan":
    let over = pieOf(SessionTabAgent(present: true, lifecycle: aslRunning,
                                     completed: 30, total: 24)).get
    check over.done == 24 and over.fraction == 1.0 and over.percent == 100
    let under = pieOf(SessionTabAgent(present: true, lifecycle: aslRunning,
                                      completed: -2, total: 24)).get
    check under.done == 0 and under.fraction == 0.0 and under.known

suite "the tooltip of an initiative's line":
  # The line draws its pie and no `n/m · p%`, so its tooltip tells the
  # milestones: in the source's own words (`progressLong`) where the source
  # gave them, else in the pie's (`pie.label`). Every host reads it from
  # `initiativeTooltip`, so this is the one place both cases are held.
  let pie = progressPie(prSuccess, "working", 3, 19, puMilestones)

  test "the source's words, when it gave them":
    let row = InitiativeRow(title: "Release 3", pie: pie,
                            progressLong: "3 of 19 milestones \xC2\xB7 16%")
    check initiativeTooltip(row) == "Release 3 \xC2\xB7 3 of 19 milestones \xC2\xB7 16%"

  test "the pie's words, when the source gave none":
    let row = InitiativeRow(title: "Release 3", pie: pie, progressLong: "")
    check pie.label == "working, 3 of 19 milestones, 16%"
    check initiativeTooltip(row) == "Release 3 \xC2\xB7 working, 3 of 19 milestones, 16%"
    let unknown = progressPie(prSuccess, "working", 0, 0, puMilestones)
    check initiativeTooltip(InitiativeRow(title: "Release 3", pie: unknown)) ==
      "Release 3 \xC2\xB7 working, " & ProgressUnknownWords

suite "a milestone's meta line, around its failing count":
  # A view draws the failing count (`1 failing`) in the error role and the
  # rest of the line around it, so the three parts must be the line once.
  test "the words before the count, the count, and the words after it":
    let m = MilestoneLine(deliverablesText: "2/5 deliverables",
                          testsText: "Tests: 2 passing, 1 failing, 3 pending", failing: 1)
    let parts = milestoneMetaParts(m)
    check parts == (before: "2/5 deliverables \xC2\xB7 Tests: 2 passing, ",
                    failing: "1 failing", after: ", 3 pending")
    check parts.before & parts.failing & parts.after ==
      "2/5 deliverables \xC2\xB7 Tests: 2 passing, 1 failing, 3 pending"
    check milestoneMetaParts(MilestoneLine(testsText: "Tests: 2 passing, 12 failing",
                                           failing: 12)) ==
      (before: "Tests: 2 passing, ", failing: "12 failing", after: "")

  test "no failing test: the whole line, nothing in the error role":
    check milestoneMetaParts(MilestoneLine(deliverablesText: "5/5 deliverables",
                                           testsText: "Tests: 4 passing")) ==
      (before: "5/5 deliverables \xC2\xB7 Tests: 4 passing", failing: "", after: "")
    check milestoneMetaParts(MilestoneLine(testsText: "no tests")) ==
      (before: "no tests", failing: "", after: "")
