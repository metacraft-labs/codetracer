## CTF-M7 slice 4b, the terminal: the inbox group as its own segment of the
## top bar, right-aligned at the end of the session strip's area (CTF-P1d
## step 8, D32): the bell with the inbox's count, then Previous and Next,
## and an `auto` mark while auto-switch is on. The group's width is taken
## off the row before the session tabs are fitted, so the group is never
## cut and no tab covers it; at a width that cannot hold it whole, it is not
## drawn at all.
##
## Pure layout and painting: `topBarLayout`, `paintTopBar` (through
## `rowText`) and `topBarHitAt` over a `TopBarModel` built here, as
## `test_plat49_chrome_shell.nim` builds them. No doubles.

import std/[strutils, unittest]

import codetracer_embed
import headless_app/session_tabs
import ../app/views/top_bar
import ../../viewmodel/viewmodels/agent_harbor_sessions_bar_words

const Bell = "\xE2\x8D\xBE"

proc group(badge = "3"; prev = true; next = true; auto = false): TopBarInboxGroup =
  TopBarInboxGroup(shown: true, bell: Bell, badge: badge, prevEnabled: prev,
                   nextEnabled: next, autoOn: auto)

proc model(g = TopBarInboxGroup(); tabs = 0): TopBarModel =
  result = TopBarModel(menu: newMenuVM(nativeFrontEndMenu("calc")),
                       omnibar: newOmnibarVM(), hoveredControl: -1,
                       inboxGroup: g)
  for i in 0 ..< tabs:
    result.tabs.add SessionTabView(title: "a session with a long title " & $i,
                                   active: i == 0, closable: true)

proc parts(lay: TopBarLayout): seq[TopBarPart] =
  for s in lay.segments: result.add s.part

suite "CTF-M7 4b: the inbox group in the top bar":
  test "with no group, the row is exactly what it was":
    for w in [60, 80, 120, 200]:
      let before = model()
      check tpInboxBell notin topBarLayout(before, w).parts
      check tpInboxPrev notin topBarLayout(before, w).parts

  test "the bell and its count, then Previous and Next, in that order":
    let m = model(group())
    let lay = topBarLayout(m, 160)
    let bell = lay.segmentOf(tpInboxBell)
    let prev = lay.segmentOf(tpInboxPrev)
    let next = lay.segmentOf(tpInboxNext)
    check bell.width == 2                 # the bell, one cell, and "3"
    check prev.col == bell.col + bell.width + 1
    check next.col == prev.col + prev.width + 1
    let row = m.rowText(160)
    check (Bell & "3") in row

  test "the group is right-aligned: it ends one cell before the row's end":
    # The row ends in the strip since the session header and its status badge
    # left the top bar (2026-11-29), so nothing follows the group.
    for w in [120, 160, 200]:
      let lay = topBarLayout(model(group()), w)
      let next = lay.segmentOf(tpInboxNext)
      check next.col + next.width + 1 == w

  test "the group is never cut: whole at every width that holds it, absent below":
    var drawnAt = 0
    for w in 20 .. 200:
      let lay = topBarLayout(model(group("12")), w)
      let bell = lay.segmentOf(tpInboxBell)
      if bell.width > 0:
        inc drawnAt
        check bell.width == 3
        check lay.segmentOf(tpInboxPrev).width == 1
        check lay.segmentOf(tpInboxNext).width == 1
      else:
        check lay.segmentOf(tpInboxPrev).width == 0
        check lay.segmentOf(tpInboxNext).width == 0
    check drawnAt > 100

  test "the session tabs give way before the group does":
    let m = model(group(), tabs = 6)
    let lay = topBarLayout(m, 110)
    check lay.segmentOf(tpInboxBell).width == 2
    # On the bar's row every tab ends before the bell; the tabs that do not
    # fit there are on rows above it (CTF-M3 slice 4e), not under the group.
    var lastTabEnd = 0
    for s in lay.segments:
      if s.part in {tpTab, tpTabMore}:
        if s.row == lay.barRow: lastTabEnd = max(lastTabEnd, s.col + s.width)
        else: check s.row < lay.barRow
    check lastTabEnd < lay.segmentOf(tpInboxBell).col

  test "the auto mark is every front-end's word for it":
    check AutoSwitchMarkText == AutoSwitchIndicatorText

  test "auto-switch on adds its mark after Next":
    let lay = topBarLayout(model(group(auto = true)), 160)
    let auto = lay.segmentOf(tpInboxAuto)
    check auto.width == AutoSwitchMarkText.len
    check auto.col == lay.segmentOf(tpInboxNext).col + 2
    check AutoSwitchMarkText in model(group(auto = true)).rowText(160)

  test "an empty inbox: the bell stays, with no count, and both steps disabled":
    let m = model(group(badge = "", prev = false, next = false))
    let lay = topBarLayout(m, 160)
    check lay.segmentOf(tpInboxBell).width == 1
    check lay.segmentOf(tpInboxPrev).width == 1

  test "a hovered part's tooltip is its own, drawn under it":
    var g = group()
    g.bellTitle = "3 tasks need input"
    g.prevTitle = "Previous item (Alt+[)"
    g.nextTitle = "Next item (Alt+])"
    var m = model(g)
    for (part, seg, title) in [(1, tpInboxBell, g.bellTitle),
                               (2, tpInboxPrev, g.prevTitle),
                               (3, tpInboxNext, g.nextTitle)]:
      m.hoveredInbox = part
      let lay = topBarLayout(m, 160)
      check m.tooltipText == title
      let a = controlTooltipArea(m, lay, 160)
      check a.row == 1
      check a.col <= lay.segmentOf(seg).col
    m.hoveredInbox = 0
    check m.tooltipText == ""

  test "each part answers its own hit":
    let lay = topBarLayout(model(group()), 160)
    check topBarHitAt(lay, lay.segmentOf(tpInboxBell).col).kind == thInboxBell
    check topBarHitAt(lay, lay.segmentOf(tpInboxPrev).col).kind == thInboxPrev
    check topBarHitAt(lay, lay.segmentOf(tpInboxNext).col).kind == thInboxNext
