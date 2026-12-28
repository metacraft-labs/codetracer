## CTF-M3 slice 4e, the terminal: the top bar's session strip right-aligned
## and spilling onto extra rows (ACI-AREQ9 and ACI-AREQ10), through the
## shared sessions-bar fit (`common/view_vocabulary/sessions_bar_fit.nim`, its
## rules 7 and 8), as the web's strip and GPUI's caption bar do:
##   - the tabs, the "+", the Agent Harbor item and the inbox group end one
##     cell before the row's end and grow leftwards, docked to each other;
##   - the omnibox keeps its width whatever the tabs; past the reserved
##     margin the tabs leave the bar's line for rows ABOVE it (at most two
##     in a terminal), each right-aligned the same way, and the bar moves
##     down by them (`barRow`);
##   - at 100 columns or less an opened Agent Harbor session's tab, which
##     the bar used to leave undrawn there, is on a row, even on a terminal
##     too short for rows otherwise.
##
## Pure layout: `topBarLayout` over a `TopBarModel` built here, as
## `test_ctf_m7_inbox_group_top_bar.nim` builds them. No doubles.

import std/unittest

import codetracer_embed
import headless_app/session_tabs
import headless_app/context_menu_model
import ../app/views/top_bar

const Bell = "\xE2\x8D\xBE"

proc model(tabs = 0; active = 0; group = false; item = "";
           agentActive = false): TopBarModel =
  result = TopBarModel(menu: newMenuVM(nativeFrontEndMenu("calc")),
                       omnibar: newOmnibarVM(), hoveredControl: -1,
                       canAddTab: true, agentHarborItem: item,
                       agentHarborItemShort: item)
  if group:
    result.inboxGroup = TopBarInboxGroup(shown: true, bell: Bell, badge: "3",
                                         prevEnabled: true, nextEnabled: true)
  for i in 0 ..< tabs:
    result.tabs.add SessionTabView(title: "session " & $i, active: i == active,
                                   closable: true,
                                   agentSession: agentActive and i == active)

proc ends(s: TopBarSegment): int = s.col + s.width

proc tabSegs(lay: TopBarLayout): seq[TopBarSegment] =
  for s in lay.segments:
    if s.part == tpTab: result.add s

suite "CTF-M3 4e terminal: the session strip is right-aligned":
  test "the strip ends one cell before the row's end, docked":
    let lay = topBarLayout(model(3), 200)
    check lay.barRow == 0
    let add = lay.segmentOf(tpTabAdd)
    check add.width > 0
    check add.ends + 1 == 200
    let ts = lay.tabSegs
    check ts.len == 3
    for k in 1 ..< ts.len:
      check ts[k].col == ts[k - 1].ends + SessionTabGapCells
    check add.col == ts[^1].ends + 1

  test "with the item and the group: the group last, at the row's end":
    let lay = topBarLayout(model(3, group = true, item = "2 sessions"), 200)
    let add = lay.segmentOf(tpTabAdd)
    let item = lay.segmentOf(tpAgentHarbor)
    let next = lay.segmentOf(tpInboxNext)
    check item.col == add.ends + 1
    check lay.segmentOf(tpInboxBell).col == item.ends + 1
    check next.ends + 1 == 200

  test "the free room is between the omnibox and the strip":
    let lay = topBarLayout(model(3), 200)
    let omni = lay.segmentOf(tpOmnibar)
    check lay.tabSegs[0].col - omni.ends > StripMarginCells

  test "the omnibox keeps its width whatever the tabs":
    let none = topBarLayout(model(0), 200).segmentOf(tpOmnibar)
    for n in [2, 6, 12]:
      checkpoint $n
      let omni = topBarLayout(model(n), 200).segmentOf(tpOmnibar)
      check omni.col == none.col and omni.width == none.width

suite "CTF-M3 4e terminal: past the margin the tabs go to rows above the bar":
  test "spilled: at most two rows, each right-aligned, the bar below them":
    let lay = topBarLayout(model(30), 160)
    check lay.barRow in 1 .. 2
    for s in lay.segments:
      if s.part == tpTab: check s.row < lay.barRow
      elif s.part in {tpMenuButton, tpOmnibar, tpTabAdd}:
        check s.row == lay.barRow
    var lastOfRow: array[2, int]
    for s in lay.segments:
      if s.part in {tpTab, tpTabMore} and s.row < lay.barRow:
        lastOfRow[s.row] = max(lastOfRow[s.row], s.ends)
    for r in 0 ..< lay.barRow:
      check lastOfRow[r] + 1 == 160

  test "past two rows the last ends in the chip, the active tab kept":
    let lay = topBarLayout(model(60, active = 50), 160)
    check lay.barRow == 2
    let chip = lay.segmentOf(tpTabMore)
    check chip.width > 0 and chip.row == 1
    var drawn = 0
    var activeDrawn = false
    for s in lay.tabSegs:
      inc drawn
      if s.index == 50: activeDrawn = true
    check activeDrawn
    check chip.index == 60 - drawn

  test "at 100 columns or less the Agent Harbor session's tab is on a row":
    for w in [100, 90, 80]:
      checkpoint $w
      let lay = topBarLayout(model(2, active = 1, agentActive = true), w)
      check lay.segmentOf(tpOmnibar).width > 0
      check lay.barRow == 1
      var shown = false
      for s in lay.tabSegs:
        if s.index == 1:
          shown = true
          check s.row == 0
      check shown

  test "a short terminal still gives the session's tab one row":
    let lay = topBarLayout(model(2, active = 1, agentActive = true), 90,
                           screenRows = 20)
    check lay.barRow == 1
    var shown = false
    for s in lay.tabSegs:
      if s.index == 1: shown = true
    check shown

suite "CTF-M3 4e terminal: the Agent Harbor item keeps the bar's line":
  test "whole where its label fits, short where only that fits, never cut":
    # The item is taken before the tabs, so tabs never squeeze it: it is
    # drawn whole while the line holds its label, then short, then not at
    # all, and both forms are drawn somewhere in the sweep.
    var m = model(4)
    m.agentHarborItem = "[2 Agent Harbor sessions]"
    m.agentHarborItemShort = "[2 AH]"
    var full, short = false
    for w in countup(40, 200, 2):
      checkpoint $w
      let lay = topBarLayout(m, w)
      let item = lay.segmentOf(tpAgentHarbor)
      if item.width > 0:
        check item.row == lay.barRow
        check lay.agentHarborText in [m.agentHarborItem, m.agentHarborItemShort]
        check item.width == lay.agentHarborText.len
        if lay.agentHarborText == m.agentHarborItem: full = true
        else: short = true
    check full and short

suite "CTF-M3 4e terminal: the caption strip is every host's":
  test "the tabs are 20 cells while they fit, 12 at the narrowest, 20 on a row":
    for t in topBarLayout(model(2), 240).tabSegs:
      check t.width == CaptionStripCells.tabMax
    let rows = topBarLayout(model(30), 160)
    check rows.barRow > 0
    for t in rows.tabSegs:
      if t.row < rows.barRow: check t.width == CaptionStripCells.tabMax

  test "a press on a tab in a row is that tab's, on its close control the close":
    let m = model(30)
    let lay = topBarLayout(m, 160)
    var checked = 0
    for t in lay.tabSegs:
      if t.row >= lay.barRow: continue
      check lay.topBarHitAt(t.col + 1, m.tabs, t.row).kind == thTab
      check lay.topBarHitAt(t.col + 1, m.tabs, t.row).index == t.index
      check lay.topBarHitAt(t.col + t.width - 2, m.tabs, t.row).kind == thTabClose
      inc checked
    check checked >= 7

suite "CTF-M3 4e terminal: the +N chip opens the menu of the tabs it hides":
  test "the chip's menu lists what it hides, hung under it":
    let m = model(60, active = 50)
    let lay = topBarLayout(m, 160)
    let chip = lay.segmentOf(tpTabMore)
    check chip.width > 0
    check lay.topBarHitAt(chip.col, m.tabs, chip.row).kind == thTabMore
    check not lay.menuFromActive
    check lay.overflowMenuAnchor == (chip.row + 1, chip.col + chip.width)
    let menu = overflowMenuOf(m.tabs, lay.hiddenTabs)
    check menu.kind == cmkSessionTabsOverflow
    check menu.entries.len == lay.hiddenTabs.len
    for k, e in menu.entries:
      check e.action == caActivateSessionTab
      check e.value == $lay.hiddenTabs[k]
    check 50 notin lay.hiddenTabs

  test "where the chip gives way, the menu opens from the active tab":
    var m = model(6, active = 4)
    m.stripOverflow = sboPopup
    var found = false
    for w in countup(60, 200):
      let lay = topBarLayout(m, w)
      if not lay.menuFromActive: continue
      found = true
      checkpoint $w
      check lay.segmentOf(tpTabMore).width == 0
      check lay.activeTab == 4
      let t = lay.segmentOf(tpTab, 4)
      check t.width > 0
      check lay.overflowMenuAnchor == (t.row + 1, t.col + t.width)
      check 4 notin lay.hiddenTabs
      break
    check found
