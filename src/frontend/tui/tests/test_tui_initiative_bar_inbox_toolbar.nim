## test_tui_initiative_bar_inbox_toolbar.nim -- the terminal initiative tab
## bar's own inbox toolbar (Previous / Next and auto-switch at its right end)
## is drawn unless its host turns it off (`inboxToolbar`). A window whose
## sessions bar carries the inbox group draws the initiative bar without it,
## so the window has one Previous / Next pair, the group's; the initiative
## bar's own stories keep it.
##
## No mocks: the initiative bar's story viewmodel over the synthetic fixture
## set, drawn by the real view onto the real canvas.

import std/unittest

import isonim/core/owner

import ../agent_harbor/ah_tui_stories
import ../agent_harbor/ah_tui_initiative_tab_bar

suite "the terminal's initiative tab bar in a window with the sessions bar's inbox group":
  test "drawn for the sessions bar, it has no Previous / Next of its own":
    # A window whose sessions bar carries the inbox group has one Previous /
    # Next pair, the group's: the initiative tab bar it draws as its
    # sessions bar leaves its own out. Drawn alone (its own stories), it
    # keeps them.
    for (toolbar, wanted) in [(true, 1), (false, 0)]:
      checkpoint "inboxToolbar = " & $toolbar
      var c = newAhCanvas(180, 4, ahPalette(dmDark))
      var vm: InitiativeTabStripVM
      var disposeRoot: proc()
      createRoot proc(dispose: proc()) =
        disposeRoot = dispose
        vm = createInitiativeTabsStoryVM("tabs")
        mountInitiativeTabBar(vm, 180)
        c.drawInitiativeTabBar(vm, 0, 0, 180, inboxToolbar = toolbar)
      check c.root.all("inbox").len == wanted
      disposeRoot()
