## CTF-M7 4b, the terminal: the inbox group as a component a story frame can
## place, not only the top bar (Note 657, for CTF-P1d step 8's sessions-bar
## frames). The pieces:
##   * `inboxGroupCells`: the cells the group takes, which a frame's fit
##     reserves before any tab (`sessions_bar_fit`'s `groupWidth`); 0 when
##     the group is not shown;
##   * `inboxGroupSegments`: where each part goes, from a given column;
##   * `drawInboxGroup`: paints the group at a row and column, in the top
##     bar's colours (`TopBarInboxColours`) unless the frame hands its own
##     (`InboxGroupColours`: the row's ground and the parts' roles).
## The top bar itself uses the same three, so a frame draws exactly what the
## bar draws: this file holds the component to the bar, cell for cell and
## style for style.
##
## Pure layout and painting over a `TopBarModel` built here, as
## `test_ctf_m7_inbox_group_top_bar.nim` builds it. No doubles.

import std/unittest

import codetracer_embed
import ../app/views/[top_bar, styled_row]
import ../app/theme/cell_style

const Bell = "\xE2\x8D\xBE"

proc group(badge = "3"; prev = true; next = false; auto = false): TopBarInboxGroup =
  TopBarInboxGroup(shown: true, bell: Bell, badge: badge, prevEnabled: prev,
                   nextEnabled: next, autoOn: auto)

proc model(g: TopBarInboxGroup): TopBarModel =
  TopBarModel(menu: newMenuVM(nativeFrontEndMenu("calc")),
              omnibar: newOmnibarVM(), hoveredControl: -1, inboxGroup: g)

proc span(lay: TopBarLayout): (int, int) =
  ## The first column and the width of the inbox parts in a top bar layout.
  var first = -1
  var last = -1
  for s in lay.segments:
    if s.part in {tpInboxBell, tpInboxPrev, tpInboxNext, tpInboxAuto}:
      if first < 0: first = s.col
      last = s.col + s.width
  if first < 0: (-1, 0) else: (first, last - first)

suite "CTF-M7 4b: the terminal's inbox group as a component":
  test "the group's cells are the width the top bar gives it":
    for g in [group(), group(badge = ""), group(badge = "12"), group(auto = true)]:
      let (_, width) = topBarLayout(model(g), 160).span
      check inboxGroupCells(g) == width
    check inboxGroupCells(TopBarInboxGroup()) == 0

  test "the segments from a column are the top bar's, shifted to it":
    let g = group(auto = true)
    let lay = topBarLayout(model(g), 160)
    let (first, _) = lay.span
    var bar: seq[(TopBarPart, int, int)]
    for s in lay.segments:
      if s.part in {tpInboxBell, tpInboxPrev, tpInboxNext, tpInboxAuto}:
        bar.add (s.part, s.col - first, s.width)
    var own: seq[(TopBarPart, int, int)]
    for s in inboxGroupSegments(g, 7):
      own.add (s.part, s.col - 7, s.width)
    check own == bar
    check inboxGroupSegments(TopBarInboxGroup(), 0).len == 0

  test "drawn at a frame's row and column, the group is the top bar's, cell for cell":
    for g in [group(), group(badge = ""), group(prev = false, next = true),
              group(auto = true)]:
      let width = 160
      var barGrid = newStyledGrid(width, 1)
      let lay = topBarLayout(model(g), width)
      paintTopBar(barGrid, model(g), lay)
      let (first, cells) = lay.span
      var frame = newStyledGrid(40, 3)
      let drawn = drawInboxGroup(frame, 2, 5, g)
      check drawn == cells
      for i in 0 ..< cells:
        check frame.runeAt(2, 5 + i) == barGrid.runeAt(0, first + i)
        check frame.styleAt(2, 5 + i) == barGrid.styleAt(0, first + i)
      check frame.rowText(0) == newStyledGrid(40, 3).rowText(0)   # nothing else painted
      check frame.rowText(1) == newStyledGrid(40, 3).rowText(1)

  test "a group that is not shown draws nothing":
    var frame = newStyledGrid(20, 1)
    check drawInboxGroup(frame, 0, 0, TopBarInboxGroup()) == 0
    check frame.rowText(0) == newStyledGrid(20, 1).rowText(0)

  test "a frame's own colours: its ground and roles, the same cells":
    let g = group(badge = "3", prev = true, next = false, auto = true)
    let own = InboxGroupColours(surface: srSurfaceStatusLine, waiting: srChromeSuccess,
                                quiet: srChromeError, enabled: srChromeInfo,
                                mark: srChromeText)
    var plain = newStyledGrid(40, 1)
    var tinted = newStyledGrid(40, 1)
    check drawInboxGroup(plain, 0, 2, g) == drawInboxGroup(tinted, 0, 2, g, own)
    for s in inboxGroupSegments(g, 2):
      let style = tinted.styleAt(0, s.col)
      check tinted.runeAt(0, s.col) == plain.runeAt(0, s.col)   # same text
      check style.surface == srSurfaceStatusLine
      case s.part
      of tpInboxBell: check style.role == srChromeSuccess      # a count: waiting
      of tpInboxPrev: check style.role == srChromeInfo       # can step
      of tpInboxNext: check style.role == srChromeError        # nowhere to go: quiet
      of tpInboxAuto: check style.role == srChromeText
      else: discard

  test "the default colours are the top bar's":
    check TopBarInboxColours == InboxGroupColours(surface: srSurfaceTopBar,
      waiting: srChromeInfo, quiet: srChromeMuted, enabled: srChromeText,
      mark: srChromeInfo)
