## CTF-M7 slice 4b, GPUI: the inbox group in the caption bar (CTF-P1d step 8,
## D32), as the terminal's (`tui/tests/test_ctf_m7_inbox_group_top_bar.nim`):
## the bell (the inbox's count a badge on it), Previous and Next, and an
## `auto` mark while auto-switch is on, right-aligned at the end of the
## strip's area. Its width is held before anything else gives way, so the
## tools, the controls, the Agent Harbor item and the tabs go first and the
## group is drawn whole or not at all.
##
## Pure functions over the shared ViewModels (`gpuiTopBarLayout`,
## `topBarHitAt`), as `test_ctf_m3_gpui_agent_harbor_top_bar.nim`. No mocks,
## no window.

import std/unittest
import codetracer_embed
import headless_app/session_tabs
import ../window_geometry
import ../window_top_bar

proc menu(): MenuVM = newMenuVM(nativeFrontEndMenu("calc"))

proc group(auto = false): GInboxGroup =
  GInboxGroup(shown: true, badge: "3", prevEnabled: true, nextEnabled: true,
              autoOn: auto)

proc tabs(n: int): seq[SessionTabView] =
  for i in 0 ..< n:
    result.add SessionTabView(title: "a session with a long title " & $i,
                              active: i == 0, closable: true)

proc layout(width: int; g = GInboxGroup(); n = 0;
            item = GAgentHarborItem()): GTopLayout =
  gpuiTopBarLayout(menu(), newOmnibarVM(), tabs(n), width, canAddTab = true,
                   agentHarbor = item, inboxGroup = g)

proc noOverlap(lay: GTopLayout): bool =
  ## No two parts on the same line overlap. The tabs that do not fit leave
  ## the bar's line for rows above it (CTF-M3 slice 4e), so each row, and the
  ## line, is checked on its own: parts on different rows share columns.
  result = true
  var prevOf: seq[(int, PxRect)]
  for s in lay.segs:
    if s.part == gtTabClose or s.rect.w == 0: continue
    var k = -1
    for i, (y, _) in prevOf:
      if y == s.rect.y: k = i
    if k < 0:
      prevOf.add (s.rect.y, s.rect)
    else:
      let prev = prevOf[k][1]
      if s.rect.x < prev.x + prev.w: return false
      prevOf[k][1] = s.rect

suite "CTF-M7 4b GPUI: the inbox group in the caption bar":
  test "with no group, the bar is exactly what it was":
    for w in [800, 1280, 1920]:
      let lay = layout(w)
      check lay.segOf(gtInboxBell).rect.w == 0
      check lay.segs == gpuiTopBarLayout(menu(), newOmnibarVM(), @[], w,
                                         canAddTab = true).segs

  test "the bell, Previous and Next, in that order, at the strip's end":
    let lay = layout(1920, group())
    let bell = lay.segOf(gtInboxBell).rect
    let prev = lay.segOf(gtInboxPrev).rect
    let next = lay.segOf(gtInboxNext).rect
    check bell.w == InboxControlWPx and prev.w == InboxControlWPx and
      next.w == InboxControlWPx
    check bell.h == InboxControlHPx
    check prev.x == bell.x + InboxControlWPx + InboxGapPx
    check next.x == prev.x + InboxControlWPx + InboxGapPx
    # The web's group: three 28 px controls 2 px apart (`session_tabs.styl`).
    check next.x + next.w - bell.x == 88
    check inboxGroupWidthPx(group()) == 88
    # The strip's end: the band's, less what no window buttons still keep.
    check next.x + next.w == lay.band.x + lay.band.w - windowButtonsReservePx(0)
    check lay.noOverlap

  test "the group is never cut: whole at every width that holds it, absent below":
    var drawnAt = 0
    for w in countup(120, 1920, 8):
      let lay = layout(w, group(), n = 4)
      let bell = lay.segOf(gtInboxBell).rect
      if bell.w > 0:
        inc drawnAt
        check lay.segOf(gtInboxPrev).rect.w == InboxControlWPx
        check lay.segOf(gtInboxNext).rect.w == InboxControlWPx
        check lay.noOverlap
      else:
        check lay.segOf(gtInboxNext).rect.w == 0
    check drawnAt > 150

  test "the tabs and the Agent Harbor item give way before the group does":
    let lay = layout(1100, group(), n = 6,
                     item = GAgentHarborItem(full: "2 Agent Harbor sessions",
                                             short: "2 AH"))
    let bell = lay.segOf(gtInboxBell).rect
    check bell.w == InboxControlWPx
    # Each gives way by ending before the bell on the bar's line, or by
    # leaving the line for a row above the band.
    for s in lay.segs:
      if s.part in {gtTab, gtTabClose, gtTabAdd, gtAgentHarbor}:
        check s.rect.x + s.rect.w <= bell.x or
              s.rect.y + s.rect.h <= lay.band.y
    check lay.noOverlap

  test "auto-switch on adds its mark after Next":
    let lay = layout(1920, group(auto = true))
    let next = lay.segOf(gtInboxNext).rect
    let auto = lay.segOf(gtInboxAuto).rect
    check auto.w > 0
    check auto.x == next.x + InboxControlWPx + InboxGapPx
    check lay.noOverlap

  test "each part answers its own hit":
    let lay = layout(1920, group())
    for part in [gtInboxBell, gtInboxPrev, gtInboxNext]:
      let r = lay.segOf(part).rect
      check lay.topBarHitAt(r.x + 2, r.y + 2).part == part

suite "CTF-M7 4b GPUI: where the bell's popover opens":
  test "under the band, its right edge at the bell's, inside the window":
    let lay = layout(1920, group())
    let bell = lay.segOf(gtInboxBell).rect
    let pop = inboxPopoverRect(lay, 1920, 1080)
    check pop.w == InboxPopoverPx
    check pop.x + pop.w == bell.x + bell.w
    check pop.y == lay.band.y + lay.band.h
    check pop.h == InboxPopoverMaxHeightPx

  test "a short or narrow window keeps it inside; no bell, no popover":
    let narrow = layout(400, group())
    if narrow.segOf(gtInboxBell).rect.w > 0:
      let pop = inboxPopoverRect(narrow, 400, 300)
      check pop.x >= 0 and pop.x + pop.w <= 400
      check pop.y + pop.h <= 300
    check inboxPopoverRect(layout(1920), 1920, 1080).w == 0
