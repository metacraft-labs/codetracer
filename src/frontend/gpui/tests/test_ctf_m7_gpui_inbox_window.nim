## CTF-M7 slice 4b, GPUI: what the window asks of the Agent Harbor host for
## the inbox (`gpui/host/agent_harbor_window.nim`): the caption bar's group,
## and Next and Previous, which switch at once and open the item's session
## as a tab through the session strip's `openSession`. A step another front-
## end takes on the same cursor opens that tab here too. Previous from the
## first item, with nothing visited, wraps to the last.
##
## The window's host procedures, driven without a renderer, as the window's
## loop drives them (`tick`), over the source the window builds
## (`newAgentHarborSource`).
##
## Test doubles, and why each is justified:
##
## - `test_support/fake_inbox_harbor` is a fake Agent Harbor server. No Agent
##   Harbor build serves the inbox stream or the cursor routes yet (`ah`
##   0.6.17 answers both 404), so nothing real can answer a step. The module
##   header says what it serves and why. These cases move to a real
##   `ah server` when one serves the routes (CTF-M7 slice 5).
##
## Checks sit outside closures: a `check` inside one records its failure in
## a global and the case still reports OK.

import std/[monotimes, os, times, unittest]
import nim_agents_isonim_viewmodels
import headless_app/welcome_tabs
import test_support/fake_inbox_harbor

import ../window_top_bar
import ../host/agent_harbor_window

proc newWindow(fake: FakeHarbor): AgentHarborWindow =
  newAgentHarborWindow(newAgentHarborSource(AgentHarborServerChoice(
    found: true, baseUrl: fake.baseUrl, origin: soConfiguration)))

proc tickUntil(w: AgentHarborWindow; tabs: var WelcomeTabs;
               done: proc(): bool; seconds = 15): bool =
  let deadline = getMonoTime() + initDuration(seconds = seconds)
  while getMonoTime() < deadline:
    discard w.tick(tabs)
    if done(): return true
    sleep(10)
  false

proc ready(w: AgentHarborWindow; tabs: var WelcomeTabs): bool =
  ## Listed, read, and the stream's resync read again (a step before that
  ## read would wait for it, as it should).
  let s = w.source
  w.tickUntil(tabs, proc(): bool =
    s.listedCount == Ids.len and s.inbox.state.val == asReady and
      s.live.connected(skInbox) and s.inbox.heldAhead.known and
      s.inbox.heldAhead.next.len == 3)

proc shown(tabs: WelcomeTabs): string =
  if tabs.welcomeShown and tabs.shownTab.kind == wtkAgentSession:
    tabs.shownTab.agentSessionId
  else: ""

suite "CTF-M7 4b GPUI: the inbox, through the window's host":
  test "the group, Next opening item-a's tab, and Previous wrapping to item-c":
    let fake = startFake()
    defer: fake.stop()
    let w = newWindow(fake)
    defer: w.close()
    var tabs = initWelcomeTabs()
    let isReady = w.ready(tabs)
    let group = w.inboxGroup
    let nextWhy = w.stepInbox(tabs, next = true)
    let afterNext = tabs.shown
    discard w.tickUntil(tabs, proc(): bool = w.source.inbox.inFlight == 0)
    let prevWhy = w.stepInbox(tabs, next = false)
    let afterPrev = tabs.shown
    discard w.tickUntil(tabs, proc(): bool = w.source.inbox.inFlight == 0)
    check isReady
    check group.shown
    check group.badge == "3"
    check group.nextEnabled and group.prevEnabled
    check nextWhy == ""
    check afterNext == sessionOf("item-a")
    check prevWhy == ""
    check afterPrev == sessionOf("item-c")
    check w.source.inbox.positionText == "3 of 3"
    check tabs.agentTabIndex(sessionOf("item-a")) >= 0
    check tabs.agentTabIndex(sessionOf("item-c")) >= 0

  test "a step another front-end takes on the same cursor opens its tab here":
    let fake = startFake()
    defer: fake.stop()
    let here = newWindow(fake)
    let there = newWindow(fake)
    defer: here.close()
    defer: there.close()
    var hereTabs = initWelcomeTabs()
    var thereTabs = initWelcomeTabs()
    let isReady = here.ready(hereTabs) and there.ready(thereTabs)
    discard there.stepInbox(thereTabs, next = true)
    let followed = here.tickUntil(hereTabs, proc(): bool =
      discard there.tick(thereTabs)
      hereTabs.shown == sessionOf("item-a"))
    check isReady
    check followed

  test "with no server: no group, and a step says why":
    let w = newAgentHarborWindow(nil)
    var tabs = initWelcomeTabs()
    check not w.inboxGroup.shown
    check w.stepInbox(tabs, next = true).len > 0
    check tabs.shown == ""
