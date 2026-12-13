## CTF-P2c: the status inks of the terminal's tab bars
## on the grounds they are drawn on. Terminal review of the initiative tab
## bar, 2026-11-26 (Light): the open `+N` chip's warning dot was 1.61:1 on
## its #b5ae9f, the error banner 3.34:1 on its card, the overflow menu's
## and the initiative popup's status dots and words 2.0-2.5:1 on #dbd6cc
## and #c8c2b5, and the `+N` chip's failure count 4.47:1 on the bar, in a
## second red beside the recordings' `+N`.
##
## Each is now resolved for its ground by the palette's one rule
## (`agent_harbor_palette.statusTextInk`, `markOn`), and this suite reads
## every one back off the real view's canvas, in both themes, at the
## laptop and sidebar sizes:
##
## * a status word or count (the popup's state word and its sessions'
##   status words, a failed `+N`'s count, the error notice) holds 4.5:1
##   (WCAG 2.2 SC 1.4.3) on the cell's own ground; the popup's session
##   status words are the Initiatives panel's one rule for them in every
##   front end (`initiativeSessionWordColour`) for the ground under them:
##   in Light the role's 800 step where it holds, a darker ink where not;
## * a status mark and a milestone bar's status segment (graphical objects)
##   hold 3:1 (SC 1.4.11) on the cell's own ground; a neutral mark (idle,
##   ended, planned, other) has no status role and is not held here;
## * a failed `+N`'s count is the recordings' `+N` failure ink at rest, so
##   the bar's failure words are one red; its progress pie (the mark's
##   place since the CTF-P1d `+N` chips took the pie) is a graphical object
##   in the pie's own error ink for the ground under it (`pieInks`), so the
##   count and the pie may be different reds;
## * the palette's rule itself: Dark keeps the roles, Light takes the
##   readable steps pinned below, and the roles they replace are under the
##   floors (the controls: each check here fails on the old inks);
## * a missing recording's button and its `+N` mark: in Light the design
##   system's orange/800 (`recordingMissingInk`, 5.66:1 on the panel), read
##   off the canvas on the panel, the only ground they are drawn on; Dark
##   keeps the warning role;
## * the popup's `needs input` header word is the session lines' ink on its
##   ground (`initiativeSessionWordColour`; round 3, 2026-11-26);
## * and one layout rule of the same bars: a cut session tab's label keeps
##   exactly `StatusWordGap` cells before its origin (round 3).
##
## No stand-ins: the stories' own viewmodels drawn by the real views onto
## the real canvas (`mountAgentHarborStoryTui`).

import std/[strutils, unittest]

import ../agent_harbor/ah_tui_stories
import ../agent_harbor/ah_tui_initiative_tab_bar
import ../../stories/[agent_harbor_stories, agent_harbor_process_switcher_stories]
import ../../viewmodel/views/agent_harbor_words

const
  Sizes = [("laptop", 180, 56), ("sidebar", 45, 56)]
  TextFloor = 4.5
  MarkFloor = 3.0

proc mount(surface, fixture: string; cols, rows: int; mode: DesignMode): AhTuiMount =
  mountAgentHarborStoryTui(surface, fixture, cols, rows, mode)

proc neutral(p: AhPalette; ink: string): bool =
  ## A mark with no status role: idle's ring, ended's grey, a milestone
  ## planned or other.
  ink in [p.iconDefault, p.endedMark, p.trackPlanned, p.plannedMark, p.iconSubtle]

proc inkProblems(m: AhTuiMount; n: AhNode; floor: float; what: string;
                 skip: AhNode = nil): seq[string] =
  ## Every drawn cell of `n` whose ink is under `floor` on its own ground,
  ## leaving out the cells of `skip` (a child held to another floor).
  if n.isNil: return
  for r in n.row ..< min(n.row + max(1, n.height), m.rows):
    for col in n.col ..< min(n.col + max(1, n.width), m.cols):
      if not skip.isNil and r >= skip.row and r < skip.row + max(1, skip.height) and
          col >= skip.col and col < skip.col + max(1, skip.width): continue
      if m.canvas.grid.runeAt(r, col).strip.len == 0: continue
      let st = m.canvas.grid.styleAt(r, col)
      let ratio = contrastOf(st.fg, st.bg)
      if ratio < floor:
        result.add what & " '" & m.canvas.grid.runeAt(r, col) & "' " & st.fg & " on " &
                   st.bg & " at (" & $r & "," & $col & "): " & formatFloat(ratio, ffDecimal, 2)

proc markProblems(m: AhTuiMount; parent: AhNode; what: string): seq[string] =
  ## Every status mark under `parent` against `MarkFloor`.
  if parent.isNil: return
  for mk in parent.all("mark"):
    let st = m.canvas.grid.styleAt(mk.row, mk.col)
    if neutral(m.canvas.p, st.fg): continue
    result.add m.inkProblems(mk, MarkFloor, what & " mark")

proc segmentProblems(m: AhTuiMount; parent: AhNode; what: string): seq[string] =
  ## A milestone bar's status segments against `MarkFloor` (planned and
  ## other are neutral).
  if parent.isNil: return
  for seg in parent.all("segment"):
    let status = seg.attr("segment").split(':')[0]
    if status in ["planned", "other"]: continue
    result.add m.inkProblems(seg, MarkFloor, what & " segment " & status)

suite "CTF-P2c: the tab bars' status inks on their grounds":
  test "the initiative popup's marks, segments, state word and status words":
    var problems: seq[string]
    var seen, words, on800, darker = 0
    for fixture in ["popup", "popup-over-panel"]:
      for (size, cols, rows) in Sizes:
        for mode in [dmDark, dmLight]:
          let m = mount("agent-harbor-initiative-tabs", fixture, cols, rows, mode)
          let where = fixture & " " & size & " " & $mode & ": "
          for popup in m.view.all("popup"):
            inc seen
            problems.add m.markProblems(popup, where & "popup")
            problems.add m.segmentProblems(popup, where & "popup")
            problems.add m.inkProblems(popup.first("state"), TextFloor, where & "state word")
            for s in popup.all("status"):
              problems.add m.inkProblems(s, TextFloor, where & "session status")
            for line in popup.all("session"):
              let word = line.first("status")
              if word.isNil or word.row >= m.rows: continue
              let attention = parseEnum[SessionAttention](line.attr("attention"))
              let st = m.canvas.grid.styleAt(word.row, word.col)
              let p = m.canvas.p
              if attention in {saNeedsInput, saRunning, saFailed}: inc words
              let wanted = p.initiativeSessionWordColour(attention, st.bg)
              if st.fg != wanted:
                problems.add where & "session status '" & word.attr("status") & "' is " & st.fg &
                             " on " & st.bg & ", not the panel's " & wanted
              # In Light, the role's 800 step wherever it holds 4.5:1 on the
              # ground, and a darker ink only where it does not.
              if mode == dmLight and attention in {saNeedsInput, saRunning, saFailed}:
                let step = p.statusStep800(pieRoleOf(attention))
                if contrastOf(step, st.bg) >= TextFloor:
                  inc on800
                  if st.fg != step:
                    problems.add where & "session status '" & word.attr("status") & "' is " &
                                 st.fg & " on " & st.bg & ", not the 800 step " & step
                else:
                  inc darker
                  if inkLuminance(st.fg) >= inkLuminance(step):
                    problems.add where & "session status '" & word.attr("status") & "' " &
                                 st.fg & " on " & st.bg & " is not darker than " & step
          m.dispose()
    check seen == 8
    # Each popup draws running and waiting sessions (three of them).
    check words >= 8 * 3
    # Light's popup drops on surface/primary/tertiary-hover (#cfccc7) over
    # the window and over a panel alike (`dropGround`). Since D-44 the card
    # is the window's own colour, and the next step 1.3:1 off it, #d9d6d1, is
    # the grey of the active tab the popup hangs from, which `dropGround`
    # passes over. On #cfccc7 green/800 is 4.45:1 and amber/800 4.43:1,
    # under the floor, so every running and needs-input word there takes
    # the darker ink (`darker`), and the 800 step holds on none (red/800,
    # 5.19:1, has no word in these popups). Before D-44 the popup over the
    # window was on the card, where the 800 steps held. "Light draws
    # orange/800, 4.5:1 on the buttons' ground" below still covers the
    # 800 step where it holds.
    check on800 == 0
    check darker > 0
    if problems.len > 0: echo problems.join("\n")
    check problems.len == 0

  test "the popup's needs-input header word is the session lines' ink on its ground":
    # Terminal review round 3 (2026-11-26): the header drew `needs input`
    # by the tab bar's rule (#9b3a12, #753317 over a panel) above session
    # lines in the Initiatives rule (now #92400e, #78350f): one word, two inks
    # on one ground.
    var problems: seq[string]
    var headers, lines = 0
    for fixture in ["popup", "popup-over-panel"]:
      for (size, cols, rows) in Sizes:
        for mode in [dmDark, dmLight]:
          let m = mount("agent-harbor-initiative-tabs", fixture, cols, rows, mode)
          let p = m.canvas.p
          let where = fixture & " " & size & " " & $mode & ": "
          for popup in m.view.all("popup"):
            let state = popup.first("state")
            if state.isNil or state.attr("state") != "needs input": continue
            inc headers
            let st = m.canvas.grid.styleAt(state.row, state.col)
            let wanted = p.initiativeSessionWordColour(saNeedsInput, st.bg)
            if st.fg != wanted:
              problems.add where & "header 'needs input' " & st.fg & " on " & st.bg &
                           ", not the session lines' " & wanted
            for line in popup.all("session"):
              let word = line.first("status")
              if word.isNil or word.row >= m.rows or line.attr("attention") != "needs-input": continue
              let ws = m.canvas.grid.styleAt(word.row, word.col)
              if ws.bg != st.bg: continue
              inc lines
              if ws.fg != st.fg:
                problems.add where & "header " & st.fg & " and session line " & ws.fg &
                             " on " & st.bg
          m.dispose()
    check headers == 8
    check lines >= 8
    if problems.len > 0: echo problems.join("\n")
    check problems.len == 0

  test "the menus' marks: overflow and sessions elsewhere":
    var problems: seq[string]
    var menus = 0
    for (surface, fixture) in [("agent-harbor-initiative-tabs", "overflow-menu-over-panel"),
                               ("agent-harbor-initiative-tabs", "overflow-menu-near-left"),
                               ("agent-harbor-initiative-tabs", "elsewhere"),
                               ("agent-harbor-initiative-tabs", "elsewhere-over-panel"),
                               ("agent-harbor-session-tabs", "menu-over-panel")]:
      for (size, cols, rows) in Sizes:
        for mode in [dmDark, dmLight]:
          let m = mount(surface, fixture, cols, rows, mode)
          for menu in m.view.all("menu"):
            inc menus
            problems.add m.markProblems(menu, fixture & " " & size & " " & $mode & ": menu " &
                                        menu.attr("menu"))
          m.dispose()
    check menus >= 16
    if problems.len > 0: echo problems.join("\n")
    check problems.len == 0

  test "the +N chip: its mark or pie at rest and open, its failure count in the bar's one red":
    var problems: seq[string]
    var chips, failed, atRest = 0
    for (surface, fixture) in [("agent-harbor-initiative-tabs", "overflow-menu-over-panel"),
                               ("agent-harbor-initiative-tabs", "overflow-menu-near-left"),
                               ("agent-harbor-initiative-tabs", "long-names"),
                               ("agent-harbor-initiative-tabs", "overflow-40"),
                               ("agent-harbor-session-tabs", "menu-over-panel"),
                               ("agent-harbor-session-tabs", "single-line-40")]:
      for (size, cols, rows) in Sizes:
        for mode in [dmDark, dmLight]:
          let m = mount(surface, fixture, cols, rows, mode)
          let where = fixture & " " & size & " " & $mode & ": "
          for chip in m.view.all("overflow"):
            inc chips
            problems.add m.markProblems(chip, where & "+N")
            if chip.attr("overflow-severity") == "failed":
              inc failed
              # The count is text, held to 4.5:1; the pie a graphical
              # object, held to 3:1 (WCAG 2.2 SC 1.4.11), as the marks.
              let pie = chip.first("pie")
              problems.add m.inkProblems(chip, TextFloor, where & "failed +N", skip = pie)
              problems.add m.inkProblems(pie, MarkFloor, where & "failed +N pie")
              # The count: at rest, on the bar, the recordings' `+N` failure
              # ink, so the bar's failure words are one red; open, on the
              # chip's own ground, the same rule's step there. The pie's
              # cell is not the count's: it is held below to the pie's ink.
              let ground = m.canvas.bgAt(chip.row, chip.col)
              if pie.isNil:
                problems.add where & "failed +N on " & ground & " draws no pie"
              else:
                let pieInk = m.canvas.p.pieInks(prError, ground).wedge
                if pie.attr("pie") != $prError or pie.attr("pie-ink") != pieInk or
                    m.canvas.grid.styleAt(pie.row, pie.col).fg != pieInk:
                  problems.add where & "failed +N on " & ground & ": its pie is " &
                               pie.attr("pie") & " in " &
                               m.canvas.grid.styleAt(pie.row, pie.col).fg &
                               ", not " & $prError & " in " & pieInk
              var inks: seq[string]
              for col in chip.col ..< chip.col + chip.width:
                if not pie.isNil and col >= pie.col and col < pie.col + pie.width: continue
                if m.canvas.grid.runeAt(chip.row, col).strip.len == 0: continue
                let fg = m.canvas.grid.styleAt(chip.row, col).fg
                if fg notin inks: inks.add fg
              let wanted = if ground == m.canvas.tone.frame: buttonStateInk(m.canvas.p, rsFailed)
                           else: m.canvas.p.statusTextInk(prError, ground)
              if ground == m.canvas.tone.frame: inc atRest
              if inks != @[wanted]:
                problems.add where & "failed +N's count on " & ground & " draws " &
                             inks.join(", ") & ", not " & wanted
          m.dispose()
    check chips >= 16
    check failed >= 2
    check atRest >= 1
    if problems.len > 0: echo problems.join("\n")
    check problems.len == 0

  test "the error notice's text":
    var problems: seq[string]
    var notices = 0
    for surface in ["agent-harbor-initiative-tabs", "agent-harbor-session-tabs"]:
      for (size, cols, rows) in Sizes:
        for mode in [dmDark, dmLight]:
          let m = mount(surface, "error", cols, rows, mode)
          for n in m.view.all("notice"):
            if n.attr("notice") != "error": continue
            inc notices
            problems.add m.inkProblems(n.first("error"), TextFloor,
                                       surface & " " & size & " " & $mode & ": error notice")
          m.dispose()
    check notices == 8
    if problems.len > 0: echo problems.join("\n")
    check problems.len == 0

suite "CTF-P2c: the palette's status inks on a ground":
  test "Dark keeps the roles; Light takes the readable steps":
    let d = ahPalette(dmDark)
    for ground in [d.ground, d.panel, d.menu, d.hover, d.activeTab]:
      check d.statusTextInk(prError, ground) == d.textError
      check d.statusTextInk(prWarning, ground) == d.textWarning
      check d.statusTextInk(prSuccess, ground) == d.textSuccess
      for att in [saNeedsInput, saRunning, saFailed, saQueued]:
        check d.markOn(d.markOf(att), ground) == d.markOf(att)
    let l = ahPalette(dmLight)
    # The recording buttons' failed ink is this rule on the panel (red/700);
    # their missing ink is orange/800 itself (`recordingMissingInk`, below).
    check l.statusTextInk(prError, l.panel) == "#b91c1c"      # red/700
    check buttonStateInk(l, rsFailed) == l.statusTextInk(prError, l.panel)
    # The error banner on the card: red/700 itself, which holds 5.99:1 there
    # since the design system's Light pass (59049b9af, cc6a6359c); it was
    # 4.47:1 before it and was taken a quarter toward the body (#951e1e).
    check l.statusTextInk(prError, l.menu) == "#b91c1c"
    # A session's status word on a ground. Dark keeps each role on every
    # ground. Light takes the role's 800 step, the design system's
    # `colors-<role>-800` primitive, wherever it holds 4.5:1: on the default
    # surface (#f8f6f2), the panel (#e6e2db) and the card (#dbd6cc).
    for ground in [d.ground, d.panel, d.menu, d.hover]:
      check d.initiativeSessionWordColour(saNeedsInput, ground) == d.textWarning
      check d.initiativeSessionWordColour(saRunning, ground) == d.textSuccess
      check d.initiativeSessionWordColour(saFailed, ground) == d.textError
    # Needs input starts from amber/800, not orange/800 (#9a3412), which is
    # only 7.8 CIEDE2000 from failed's red/800.
    check l.statusStep800(prWarning) == "#92400e"   # amber/800
    check deltaE2000(l.statusStep800(prWarning), l.statusStep800(prError)) >= 12.0
    check l.statusStep800(prSuccess) == "#166534"   # green/800
    check l.statusStep800(prError) == "#991b1b"     # red/800
    for att in [saNeedsInput, saRunning, saFailed]:
      for ground in [l.ground, l.panel, l.menu]:
        check l.initiativeSessionWordColour(att, ground) == l.statusStep800(pieRoleOf(att))
    # Light's hover is #d9d6d1 since the design system's Light pass
    # (59049b9af, cc6a6359c), and every 800 step holds 4.5:1 on it (amber
    # 4.89, green 4.92, red 5.73:1).
    for role in [prWarning, prSuccess, prError]:
      check contrastOf(l.statusStep800(role), l.hover) >= TextFloor
    check l.initiativeSessionWordColour(saNeedsInput, l.hover) == "#92400e"   # amber/800
    check l.initiativeSessionWordColour(saRunning, l.hover) == "#166534"      # green/800
    check l.initiativeSessionWordColour(saFailed, l.hover) == "#991b1b"       # red/800
    # The fallbacks still hold where an 800 step does not: on #c8c2b5 (Light's
    # hover before that pass) amber and green/800 fall under it (4.00 and
    # 4.02:1), so needs input takes amber/900 and running is taken a quarter
    # toward the body text; red/800 holds.
    const oldHover = "#c8c2b5"
    check contrastOf(l.statusStep800(prWarning), oldHover) < TextFloor
    check contrastOf(l.statusStep800(prSuccess), oldHover) < TextFloor
    check contrastOf(l.statusStep800(prError), oldHover) >= TextFloor
    check l.initiativeSessionWordColour(saNeedsInput, oldHover) ==
      DesignPrimitiveHex[dpColorsAmber900][dmLight]
    check l.initiativeSessionWordColour(saRunning, oldHover) == "#1a5530"
    check l.initiativeSessionWordColour(saFailed, oldHover) == "#991b1b"
    # Needs input on every Light ground: amber/800 where it holds 4.5:1,
    # amber/900 where it does not, and the darkest for an unknown ground.
    # Since 59049b9af and cc6a6359c amber/800 holds on all of them.
    for (ground, ink, ratio) in [
        (l.ground, "#92400e", 6.56),                                          # stripe
        (DesignTokenHex[dtColorsUiSurfaceBaseRaised][dmLight], "#92400e", 6.56),  # raised
        (l.panel, "#92400e", 6.11),
        (l.menu, "#92400e", 6.56),                                            # card
        (DesignTokenHex[dtColorsUiSurfaceBaseCanvas][dmLight], "#92400e", 5.48),  # canvas
        (l.hover, "#92400e", 4.89),
        ("", "#92400e", 4.89)]:
      let got = l.initiativeSessionWordColour(saNeedsInput, ground)
      check got == ink
      check abs(contrastOf(got, if ground.len > 0: ground else: l.hover) - ratio) < 0.01
    check DesignTokenHex[dtColorsUiSurfaceBaseRaised][dmLight] == "#f7f6f4"
    check DesignTokenHex[dtColorsUiSurfaceBaseCanvas][dmLight] == "#e4e2df"
    # A cell with no ground is taken as the darkest one.
    check l.initiativeSessionWordColour(saRunning, "") == "#166534"
    for att in [saNeedsInput, saRunning, saFailed]:
      for ground in [l.panel, l.menu, l.ground, l.hover]:
        check contrastOf(l.initiativeSessionWordColour(att, ground), ground) >= TextFloor
    # Every other state is in the label role, on every ground.
    for att in [saIdle, saQueued, saEnded]:
      for ground in [l.panel, l.hover]:
        check l.initiativeSessionWordColour(att, ground) == l.textLabel
        check d.initiativeSessionWordColour(att, ground) == d.textLabel
    # The `+N` chip's failure on the bar: red/700, the recordings' red.
    check l.statusTextInk(prError, l.ground) == "#b91c1c"
    # The open chip's warning dot: the pie's warning ink on that fill.
    check l.markOn(l.markOf(saNeedsInput), l.tertiary).colour ==
      l.pieInks(prWarning, l.tertiary).wedge
    for ground in [l.ground, l.panel, l.menu, l.hover, l.tertiary]:
      for role in [prWarning, prSuccess, prInfo, prError]:
        check contrastOf(l.statusTextInk(role, ground), ground) >= TextFloor
      for att in [saNeedsInput, saRunning, saFailed, saQueued]:
        check contrastOf(l.markOn(l.markOf(att), ground).colour, ground) >= MarkFloor

  test "Light's own roles clear the floors there since the design system's Light pass":
    # These were the controls -- each of Light's own roles fell under its
    # floor here (1.61, 3.34, 2.28, 1.86, 4.47:1), which is why Light takes
    # the readable steps above. The design system's Light pass (59049b9af,
    # cc6a6359c) lifted every one of them over it. Whether the terminal
    # should now draw the roles themselves instead of the 800 steps is the
    # design system's call (codetracer-design-system, with #16); until it is
    # made, a role that falls back under its floor reddens this case.
    let l = ahPalette(dmLight)
    check contrastOf(l.iconWarning, l.tertiary) >= MarkFloor     # 5.04
    check contrastOf(l.textError, l.menu) >= TextFloor           # 5.99
    check contrastOf(l.textSuccess, l.menu) >= TextFloor         # 6.60
    check contrastOf(l.iconSuccess, l.hover) >= MarkFloor        # 4.92
    check contrastOf(l.textError, l.ground) >= TextFloor         # 5.99
    check contrastOf(tokenHexOf(dtColorsUiTextErrorPrimaryHover, dmLight), l.menu) >= TextFloor  # 7.69
    # A mark with no status role is left as it is.
    let planned = l.markOf(mscPlanned)
    check l.markOn(planned, l.tertiary) == planned

suite "CTF-P2c: a missing recording's ink":
  test "Light draws orange/800, 4.5:1 on the buttons' ground; Dark keeps the role":
    let l = ahPalette(dmLight)
    let d = ahPalette(dmDark)
    # Light: the design system's orange/800 from the Nim table, not a mix.
    check l.recordingMissingInk == DesignPrimitiveHex[dpColorsWarning800][dmLight]
    check l.recordingMissingInk == "#9a3412"
    check buttonStateInk(l, rsMissing) == DesignPrimitiveHex[dpColorsWarning800][dmLight]
    check abs(contrastOf(l.recordingMissingInk, l.panel) - 6.30) < 0.01
    check contrastOf(buttonStateInk(l, rsMissing), l.panel) >= TextFloor
    # Not amber: a missing recording is not `needs input`.
    check buttonStateInk(l, rsMissing) != l.statusStep800(prWarning)
    # Dark: unchanged, the warning role's text step.
    check d.recordingMissingInk == d.textWarning
    check buttonStateInk(d, rsMissing) == d.textWarning
    check buttonStateInk(d, rsMissing) == d.statusTextInk(prWarning, d.panel)

  test "every missing button and +N mark is drawn on the panel in that ink":
    # Read off the real views' canvas: each cell drawn in a missing
    # recording's ink sits on the panel, where it holds 4.5:1 (SC 1.4.3);
    # it is drawn on no other ground, so no other ground has to hold it.
    var problems: seq[string]
    var buttons, marks = 0
    var mounts: seq[(string, string)]
    for fixture in processSwitcherFixtures:
      mounts.add ("agent-harbor-process-switcher", fixture)
    for fixture in initiativeTabsFixtures:
      mounts.add ("agent-harbor-initiative-tabs", fixture)
    for (surface, fixture) in mounts:
      for (size, cols, rows) in Sizes:
        for mode in [dmDark, dmLight]:
          let m = mount(surface, fixture, cols, rows, mode)
          let p = m.canvas.p
          let ink = p.recordingMissingInk
          let where = surface & " " & fixture & " " & size & " " & $mode & ": "
          for b in m.view.all("recording"):
            if b.attr("recording-state") != "missing" or b.attr("recording-active") == "true":
              continue
            if b.row >= m.rows: continue
            inc buttons
            for col in b.col ..< b.col + b.width:
              if m.canvas.grid.runeAt(b.row, col).strip.len == 0: continue
              let st = m.canvas.grid.styleAt(b.row, col)
              if st.fg != ink or st.bg != p.panel:
                problems.add where & "missing button '" & m.canvas.grid.runeAt(b.row, col) &
                             "' " & st.fg & " on " & st.bg & ", not " & ink & " on " & p.panel
          for chip in m.view.all("recordings-hidden"):
            if chip.attr("recordings-hidden-severity") != $hsNeedsInput: continue
            for mk in chip.all("mark"):
              inc marks
              let st = m.canvas.grid.styleAt(mk.row, mk.col)
              let wanted = if mode == dmDark: p.markOf(saNeedsInput).colour else: ink
              if st.fg != wanted or st.bg != p.panel:
                problems.add where & "missing +N mark " & st.fg & " on " & st.bg &
                             ", not " & wanted & " on " & p.panel
          m.dispose()
    check buttons > 0
    echo "missing buttons read: ", buttons, ", missing +N marks read: ", marks
    if problems.len > 0: echo problems.join("\n")
    check problems.len == 0

suite "CTF-P2c: a cut session tab's gap before its origin":
  test "a cut label keeps exactly StatusWordGap cells before the origin":
    # Terminal review round 3 (2026-11-26): where the cut fell after a
    # space, the space went with it (no space before the "…") and the origin
    # stood three cells off (`Persist the…   TUI`); now always two.
    var problems: seq[string]
    var cut, afterSpace = 0
    for fixture in ["multi-line", "multi-line-40", "focused-initiative", "single-line",
                    "single-line-40", "long-names"]:
      for (size, cols, rows) in Sizes:
        for mode in [dmDark, dmLight]:
          let m = mount("agent-harbor-session-tabs", fixture, cols, rows, mode)
          for tab in m.view.all("tab"):
            let label = tab.first("label")
            let origin = tab.first("origin")
            if label.isNil or origin.isNil or label.row >= m.rows: continue
            let full = label.attr("label")
            if widthOf(full) <= label.width: continue   # whole: the layout's own gap
            inc cut
            let cells = label.width
            if cells < widthOf(full) and cellSlice(full, cells - 1, cells) == " ":
              inc afterSpace
            let gap = origin.col - (label.col + label.width)
            if gap != StatusWordGap:
              problems.add fixture & " " & size & " " & $mode & ": '" & full & "' cut to " &
                           $label.width & " cells, " & $gap & " before its origin"
          m.dispose()
    check cut > 0
    check afterSpace > 0   # a cut that fell after a space is among them
    if problems.len > 0: echo problems.join("\n")
    check problems.len == 0
