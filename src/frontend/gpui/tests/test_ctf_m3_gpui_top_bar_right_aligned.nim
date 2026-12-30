## CTF-M3 slice 4e, GPUI: the caption bar's session strip right-aligned and
## spilling onto extra rows (ACI-AREQ9 and ACI-AREQ10), through the shared
## sessions-bar fit (`common/view_vocabulary/sessions_bar_fit.nim`, its rules 7
## and 8), as the web's strip and the terminal's top bar do:
##   - the tabs, the "+", the Agent Harbor item and the inbox group end at
##     the window buttons and grow leftwards, docked to each other;
##   - the free room is left of them, and they never come nearer the
##     omnibox than the reserved margin (`StripMarginPx`);
##   - the omnibox keeps its width whatever the tabs: past the margin the
##     tabs leave the line for extra rows above the bar (the band moves down
##     by the rows, the sessions bar's rows band), each row right-aligned
##     within the window's insets, at most three, the last ending in the
##     `+N` chip;
##   - the tabs are the caption strip's in every host
##     (`sessions_bar_fit.captionStripFitInput`): 6em to 10em on the line,
##     10em on a row;
##   - the chip opens the `+N` menu of the tabs it hides, hung from its right
##     edge, or from the active tab when the chip gave way to it;
##   - at the narrowest widths the omnibox keeps the line and the tabs are
##     on a row, the active one always drawn.
##
## Pure functions over the shared ViewModels (`gpuiTopBarLayout`), as
## `test_ctf_m7_gpui_inbox_group_top_bar.nim`. No mocks, no window.

import std/unittest
import codetracer_embed
import headless_app/session_tabs
import headless_app/context_menu_model
import ../window_geometry
import ../window_top_bar

proc menu(): MenuVM = newMenuVM(nativeFrontEndMenu("calc"))

proc tabs(n: int; active = 0): seq[SessionTabView] =
  for i in 0 ..< n:
    result.add SessionTabView(title: "session " & $i, active: i == active,
                              closable: true)

const Buttons: GWindowButtons = (@[], @[gwbMinimize, gwbMaximize, gwbClose])

proc layout(width, n: int; active = 0; group = false;
            item = ""; overflow = sboRows): GTopLayout =
  gpuiTopBarLayout(menu(), newOmnibarVM(), tabs(n, active), width,
                   canAddTab = true, windowButtons = Buttons,
                   agentHarbor = GAgentHarborItem(full: item, short: item),
                   inboxGroup = GInboxGroup(shown: group, badge: "3",
                                            prevEnabled: true, nextEnabled: true),
                   overflow = overflow)

proc rowEndOf(width: int): int = width - SessionsBarRowInsetPx

proc right(r: PxRect): int = r.x + r.w

proc stripEndOf(width: int): int = width - windowButtonsReservePx(3)

proc tabSegs(lay: GTopLayout): seq[GTopSeg] =
  for s in lay.segs:
    if s.part == gtTab: result.add s

proc onLine(lay: GTopLayout; s: GTopSeg): bool = s.rect.y >= lay.band.y

suite "CTF-M3 4e GPUI: the session strip is right-aligned":
  test "the strip ends at the window buttons, each part docked to the next":
    let lay = layout(1920, 3)
    let add = lay.segOf(gtTabAdd).rect
    check add.w > 0
    check right(add) == stripEndOf(1920)
    let ts = lay.tabSegs
    check ts.len == 3
    for k in 1 ..< ts.len:
      check ts[k].rect.x == right(ts[k - 1].rect) + SessionTabGapPx
    check add.x == right(ts[^1].rect) + SessionTabGapPx
    check lay.rowsBandPx == 0
    check lay.band.y == 0

  test "with the item and the group: the group last, at the window buttons":
    let lay = layout(1920, 3, group = true, item = "2 sessions")
    let add = lay.segOf(gtTabAdd).rect
    let item = lay.segOf(gtAgentHarbor).rect
    let bell = lay.segOf(gtInboxBell).rect
    check item.w > 0 and bell.w > 0
    check item.x == right(add) + SessionTabGapPx
    check bell.x == right(item) + SessionTabGapPx
    var groupEnd = 0
    for s in lay.segs:
      if s.part in {gtInboxBell, gtInboxPrev, gtInboxNext, gtInboxAuto}:
        groupEnd = max(groupEnd, right(s.rect))
    check groupEnd == stripEndOf(1920)

  test "the free room is left of the strip, past the reserved margin":
    let lay = layout(1920, 3)
    let omni = lay.segOf(gtOmnibar).rect
    check lay.tabSegs[0].rect.x - right(omni) > StripMarginPx

  test "the omnibox keeps its width whatever the tabs":
    # Its place on the line and its width never change; only the whole band
    # moves down by the rows the tabs spilled onto above it.
    let none = layout(1920, 0).segOf(gtOmnibar).rect
    for n in [2, 6, 12, 30]:
      checkpoint $n
      let lay = layout(1920, n)
      let omni = lay.segOf(gtOmnibar).rect
      check omni.x == none.x and omni.w == none.w and omni.h == none.h
      check omni.y == none.y + lay.rowsBandPx

suite "CTF-M3 4e GPUI: past the margin the tabs go to rows above the bar":
  test "grown to the margin, then onto a row":
    # The most tabs the line holds: the first of them never nearer the
    # omnibox than the margin; one more and every tab leaves the line.
    var n = 2
    while layout(1920, n + 1).rowsBandPx == 0: inc n
    let full = layout(1920, n)
    let omni = full.segOf(gtOmnibar).rect
    check full.tabSegs[0].rect.x >= right(omni) + StripMarginPx
    let over = layout(1920, n + 1)
    check over.rowsBandPx > 0
    check over.band.y == over.rowsBandPx
    for s in over.tabSegs:
      check not over.onLine(s)
      check s.rect.y + s.rect.h <= over.band.y
    # The "+" stays on the line, docked at the window buttons.
    let add = over.segOf(gtTabAdd).rect
    check over.onLine(GTopSeg(rect: add))
    check right(add) == stripEndOf(1920)

  test "each row is right-aligned within the window's insets":
    let lay = layout(1920, 30)
    check lay.rowsBandPx > 0
    var rowEnds: seq[int]
    var lastY = -1
    for s in lay.tabSegs:
      if s.rect.y != lastY:
        rowEnds.add right(s.rect)
        lastY = s.rect.y
      else:
        rowEnds[^1] = right(s.rect)
    check rowEnds.len >= 2
    for k in 0 ..< rowEnds.len - 1:
      check rowEnds[k] == rowEndOf(1920)
    # A row is the sessions bar's: 28px, under the band's padding.
    var ys: seq[int]
    for s in lay.tabSegs:
      if s.rect.y notin ys: ys.add s.rect.y
    for k in 1 ..< ys.len:
      check ys[k] - ys[k - 1] == SessionsBarRowPx
    check lay.rowsBandPx == rowsBandPx(ys.len)

  test "past three rows the last ends in the chip, the active tab kept":
    let lay = layout(1440, 80, active = 70)
    var ys: seq[int]
    for s in lay.tabSegs:
      if s.rect.y notin ys: ys.add s.rect.y
    check ys.len == 3
    let chip = lay.segOf(gtTabMore)
    check chip.rect.w > 0
    check chip.rect.y == ys[^1]
    check chip.rect.w == SessionsBarChipPx
    # The chip keeps its margin after it, as the session strip's does.
    check right(chip.rect) + SessionsBarChipGapPx == rowEndOf(1440)
    var drawn = 0
    var activeDrawn = false
    for s in lay.tabSegs:
      inc drawn
      if s.index == 70: activeDrawn = true
    check activeDrawn
    check chip.index == 80 - drawn

  test "at the narrowest width the omnibox keeps the line, the tab on a row":
    let lay = layout(560, 2, active = 1)
    check lay.segOf(gtOmnibar).rect.w > 0
    check lay.rowsBandPx > 0
    var activeDrawn = false
    for s in lay.tabSegs:
      if s.index == 1: activeDrawn = true
      check not lay.onLine(s)
    check activeDrawn

suite "CTF-M3 4e GPUI: the caption strip is every host's":
  test "the tabs are 10em while they fit, 6em at the narrowest, 10em on a row":
    let wide = layout(1920, 2)
    for t in wide.tabSegs: check t.rect.w == CaptionStripPx.tabMax
    var shrunk = false
    for w in countup(800, 1920, 8):
      let lay = layout(w, 6)
      if lay.rowsBandPx > 0: continue
      for t in lay.tabSegs:
        check t.rect.w in CaptionStripPx.tabMin .. CaptionStripPx.tabMax
        if t.rect.w < CaptionStripPx.tabMax: shrunk = true
    check shrunk
    let rows = layout(1440, 30)
    check rows.rowsBandPx > 0
    for t in rows.tabSegs: check t.rect.w == CaptionStripPx.tabMax
    check SessionTabGapPx == 6

  test "a press on a tab in a row is that tab's, on its close control the close":
    let lay = layout(1440, 30)
    var checked = 0
    for t in lay.tabSegs:
      if lay.onLine(t): continue
      let hit = lay.topBarHitAt(t.rect.x + 4, t.rect.y + 4)
      check hit.part == gtTab and hit.index == t.index
      let close = lay.segOf(gtTabClose, t.index).rect
      check close.w > 0
      let onClose = lay.topBarHitAt(close.x + 2, close.y + 2)
      check onClose.part == gtTabClose and onClose.index == t.index
      inc checked
    check checked >= 8

suite "CTF-M3 4e GPUI: the +N chip opens the menu of the tabs it hides":
  test "the chip is the strip's, and its menu lists what it hides, hung from it":
    let lay = layout(1440, 80, active = 70)
    let chip = lay.segOf(gtTabMore).rect
    check chip.w == SessionsBarChipPx
    check lay.topBarHitAt(chip.x + 4, chip.y + 4).part == gtTabMore
    check not lay.menuFromActive
    check lay.overflowMenuAnchor == (right(chip), chip.y + chip.h)
    let menu = overflowMenuOf(tabs(80, 70), lay.hiddenTabs)
    check menu.kind == cmkSessionTabsOverflow
    check menu.entries.len == lay.hiddenTabs.len
    for k, e in menu.entries:
      check e.action == caActivateSessionTab and e.carriesValue
      check e.value == $lay.hiddenTabs[k]
      check e.label == "session " & $lay.hiddenTabs[k]
    check 70 notin lay.hiddenTabs

  test "where the chip gives way, the menu opens from the active tab":
    # Under popup, a line with room for the active tab alone and not the
    # chip beside it (the fit's rule 6).
    var found = false
    for w in countup(700, 1300, 2):
      let lay = layout(w, 6, active = 4, overflow = sboPopup)
      if not lay.menuFromActive: continue
      found = true
      checkpoint $w
      check lay.segOf(gtTabMore).rect.w == 0
      check lay.activeTab == 4
      let t = lay.segOf(gtTab, 4).rect
      check t.w > 0
      check lay.overflowMenuAnchor == (right(t), t.y + t.h)
      check lay.hiddenTabs.len == 5 and 4 notin lay.hiddenTabs
      break
    check found
