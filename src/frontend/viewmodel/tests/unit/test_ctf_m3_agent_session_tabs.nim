## Agent Harbor session tabs in CodeTracer's one tab strip (manager decision
## D88, 2026-11-27: an opened Agent Harbor session is a CodeTracer session
## tab of a new kind, an agent session with no trace).
##
## They are kept with the welcome and folder tabs (`welcome_tabs`), the tabs
## that are not replay slots, and the strip is the slots' tabs followed by
## them. Pure: an empty `HeadlessApp` and the tab list, no renderer, no
## session, so nothing here is mocked.

import std/unittest

import headless_app/headless_app
import headless_app/welcome_tabs

proc titles(app: HeadlessApp; w: WelcomeTabs): seq[string] =
  for t in app.stripTabsOf(w): result.add t.label

suite "agent session tabs":
  test "opening an agent session adds its tab, shown, after the others":
    let app = newHeadlessApp()
    var w = initWelcomeTabs()
    discard w.addWelcomeTab()
    let at = w.openAgentSessionTab("s1", "Fix the uploader", "running · CLI")
    check at == 1
    check w.active == 1
    check w.tabs[1].kind == wtkAgentSession
    check w.tabs[1].agentSessionId == "s1"
    check titles(app, w) == @["Welcome", "Fix the uploader"]
    let tabs = app.stripTabsOf(w)
    check tabs[1].active
    check not tabs[0].active
    check tabs[1].tooltip == "running · CLI"

  test "opening a session that has a tab shows that tab, never a second":
    var w = initWelcomeTabs()
    discard w.openAgentSessionTab("s1", "one", "")
    discard w.openAgentSessionTab("s2", "two", "")
    let again = w.openAgentSessionTab("s1", "one", "")
    check again == 0
    check w.active == 0
    check w.tabs.len == 2

  test "the tabs follow the opened sessions: a gone session's tab closes":
    var w = initWelcomeTabs()
    discard w.addWelcomeTab()
    discard w.openAgentSessionTab("s1", "one", "")
    discard w.openAgentSessionTab("s2", "two", "")
    # The strip's opened sessions are now only s2, retitled; s1 was removed
    # on the server (or its tab was closed through the strip).
    w.syncAgentSessionTabs(@[AgentTabInfo(id: "s2", title: "two, renamed",
                                          tooltip: "ended")])
    check w.tabs.len == 2
    check w.tabs[0].kind == wtkWelcome
    check w.tabs[1].agentSessionId == "s2"
    check w.tabs[1].agentTitle == "two, renamed"
    check w.tabs[1].agentTooltip == "ended"
    # s2 was the shown tab and stays shown.
    check w.active == 1

  test "a shown agent tab that goes away shows the session tabs again":
    var w = initWelcomeTabs()
    discard w.openAgentSessionTab("s1", "one", "")
    w.syncAgentSessionTabs(@[])
    check w.tabs.len == 0
    check not w.welcomeShown

  test "the agent tab's ids in the strip follow the welcome tabs' rule":
    let app = newHeadlessApp()
    var w = initWelcomeTabs()
    discard w.openAgentSessionTab("s1", "one", "")
    let r = app.stripTabAt(w, 0)
    check r.isWelcome
    check r.welcomeIndex == 0
    check w.agentTabIndex("s1") == 0
    check w.agentTabIndex("nope") == -1

suite "the editor's tab while Agent Harbor tabs are open (Edit mode, D91)":
  test "no Agent Harbor tab: no editor tab, the strip is as it was":
    let app = newHeadlessApp()
    var w = initWelcomeTabs()
    discard w.addWelcomeTab()
    check titles(app, w) == @["Welcome"]
    check app.stripTabsOf(w, editorTitle = "main.nim").len == 1

  test "with one, the editor's tab is first, never closable, active while shown":
    let app = newHeadlessApp()
    var w = initWelcomeTabs()
    discard w.openAgentSessionTab("s1", "one", "")
    let tabs = app.stripTabsOf(w, editorTitle = "main.nim")
    check tabs.len == 2
    check tabs[0].label == "main.nim"
    check not tabs[0].closable
    check not tabs[0].active      # the agent tab is shown
    check tabs[1].active
    check tabs[1].closable
    # Switching back to the editor keeps the agent tab.
    w.active = -1
    let back = app.stripTabsOf(w, editorTitle = "main.nim")
    check back.len == 2
    check back[0].active
    check not back[1].active

  test "the strip's indices resolve the editor's tab first":
    let app = newHeadlessApp()
    var w = initWelcomeTabs()
    discard w.openAgentSessionTab("s1", "one", "")
    let editor = app.stripTabAt(w, 0, editorTitle = "Editor")
    check editor.isEditor
    let agent = app.stripTabAt(w, 1, editorTitle = "Editor")
    check not agent.isEditor
    check agent.isWelcome
    check agent.welcomeIndex == 0
    # Without an editor title, nothing moves.
    check not app.stripTabAt(w, 0).isEditor
    check app.stripTabAt(w, 0).welcomeIndex == 0
