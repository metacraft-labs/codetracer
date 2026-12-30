## test_gpui_initiative_bar_inbox_toolbar.nim -- the GPUI initiative tab
## bar's own inbox toolbar (Previous / Next and auto-switch at its right end)
## is drawn unless its host turns it off (`inboxToolbar`). A window whose
## sessions bar carries the inbox group draws the initiative bar without it,
## so the window has one Previous / Next pair, the group's; the initiative
## bar's own stories keep it.
##
## No mocks: the initiative bar's story viewmodel over the synthetic fixture
## set, drawn by the real view into isonim-gpui's element tree.

import std/[json, strutils, unittest]

import isonim/core/owner
import isonim_gpui/renderer
from isonim_gpui/bindings import gpui_reset_tree

import ../agent_harbor/ah_initiative_tab_bar
import ../agent_harbor/ah_theme
from ../../stories/agent_harbor_stories import createInitiativeTabsStoryVM
import nim_agents_isonim_viewmodels/agent_harbor/initiative_tabs_vm

let r = GpuiRenderer()

proc facts(n: JsonNode; name: string; into: var int) =
  ## How many elements under `n` carry the `data-ah-<name>` fact.
  let attrs = n{"attributes"}
  if attrs.kind == JObject and attrs{"data-ah-" & name}.getStr.len > 0: inc into
  for c in n{"children"}.getElems: facts(c, name, into)

suite "the initiative tab bar in a window with the sessions bar's inbox group":
  test "drawn for the sessions bar, it has no Previous / Next of its own":
    # A window whose sessions bar carries the inbox group has one Previous /
    # Next pair, the group's: the initiative tab bar it draws as its
    # sessions bar leaves its own out. Drawn alone (its own stories), it
    # keeps them.
    for (toolbar, wanted) in [(true, 1), (false, 0)]:
      checkpoint "inboxToolbar = " & $toolbar
      gpui_reset_tree()
      let host = r.createElement("div")
      var vm: InitiativeTabStripVM
      var dr: proc()
      createRoot proc(dispose: proc()) =
        dr = dispose
        vm = createInitiativeTabsStoryVM("tabs")
        r.mountInitiativeTabBar(host, vm, ahPalette(dmDark), 1440, inboxToolbar = toolbar)
      var drawn = 0
      facts(parseJson(renderPlanJson(r, host)), "inbox", drawn)
      check drawn == wanted
      dr()
