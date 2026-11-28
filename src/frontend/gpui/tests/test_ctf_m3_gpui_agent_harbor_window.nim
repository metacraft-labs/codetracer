## test_ctf_m3_gpui_agent_harbor_window.nim — CTF-M3, the window's half of
## slice 3b: the GPUI window's Agent Harbor glue (`agent_harbor_window`), the
## part of the window that decides what its top bar's item says, what the
## session list holds, which tab a chosen session opens, what that tab shows
## and what closing it does (manager decisions D88 and D91; operator
## decision 2026-11-26, only sessions the operator opens get a tab).
##
## The window draws what this glue answers and routes its presses to it
## (`main.nim`); the glue holds no renderer, so it is tested here without a
## window, against a private, real `ah server` (nim-agent-harbor's
## `testing/real_server`) through the same host source the terminal builds
## (`headless_app/agent_harbor_host`). The strip's tabs are read the way the
## window reads them (`stripTabsOf`). No mocks.
##
## When no `ah` binary is available the cases are skipped with the reason
## printed.

import std/[monotimes, os, sequtils, strutils, times, unittest]

import nim_agent_harbor
import nim_agent_harbor/testing/real_server
import codetracer_embed
import nim_agents_isonim_viewmodels
import headless_app/headless_app
import headless_app/welcome_tabs
import headless_app/pane_clicks
import headless_app/agent_harbor_host
import ../host/agent_harbor_window
import ../window_top_bar

const apiKey = "codetracer-gpui-strip-key"

proc gitRepo(dir: string) =
  createDir(dir)
  doAssert execShellCmd("git init -q -b main " & quoteShell(dir) &
    " && git -C " & quoteShell(dir) &
    " -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m i") == 0

proc createSessions(server: RealServer; prompts: openArray[string]): seq[string] =
  let repoDir = server.root / "repo"
  if not dirExists(repoDir): gitRepo(repoDir)
  let creator = newHarborClient(server.baseUrl, nativeTransport(),
    apiKeyAuth(apiKey))
  for p in prompts:
    result.add creator.createTask(probeTask(repoDir, p)).sessionIds[0]

proc tickUntil(w: AgentHarborWindow; tabs: var WelcomeTabs;
               done: proc(): bool; seconds = 30): bool =
  let deadline = getMonoTime() + initDuration(seconds = seconds)
  while getMonoTime() < deadline:
    discard w.tick(tabs)
    if done(): return true
    sleep(20)
  false

proc windowOver(server: RealServer): AgentHarborWindow =
  newAgentHarborWindow(newAgentHarborSource(AgentHarborServerChoice(
    found: true, baseUrl: server.baseUrl, apiKey: apiKey,
    origin: soConfiguration)))

let binary = serverBinary()

template needsServer(body: untyped) =
  if binary.len == 0:
    echo "SKIPPED: no Agent Harbor server binary: `ah` is not on PATH and " &
      "AH_SERVER_BIN is unset"
    skip()
  else:
    body

suite "CTF-M3 GPUI: Agent Harbor sessions in the window":
  test "the item lists the sessions; a chosen one opens a tab that shows it; closing returns it":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let ids = server.createSessions(["window probe 0", "window probe 1"])
      let w = server.windowOver()
      defer: w.close()
      let app = newHeadlessApp()
      var tabs = initWelcomeTabs()
      let listed = w.tickUntil(tabs, proc(): bool = w.source.listedCount == 2)
      let itemBefore = w.topBarItem
      let menu = w.sessionsMenu
      let menuLabels = menu.entries.mapIt(it.label)
      let chosen = menu.entries[0].value
      let why = w.openSession(tabs, chosen)
      discard w.tick(tabs)
      let shown = tabs.shownTab
      let strip = app.stripTabsOf(tabs)
      let view = w.shownView(tabs)
      let itemOpened = w.topBarItem
      # The window's caption bar draws that tab alone, with its close control.
      let lay = gpuiTopBarLayout(newMenuVM(nativeFrontEndMenu("calc")),
                                 newOmnibarVM(), strip, 1920,
                                 agentHarbor = itemOpened)
      let closed = w.closeSessionTab(tabs, tabs.agentTabIndex(chosen))
      discard w.tick(tabs)
      check listed
      check itemBefore.full == "2 Agent Harbor sessions"
      check itemBefore.short == "2 AH"
      check menu.kind == cmkAgentHarborSessions
      check menuLabels.len == 2
      check "window probe 0" in menuLabels and "window probe 1" in menuLabels
      check chosen in ids
      check why == ""
      check shown.kind == wtkAgentSession
      check shown.agentSessionId == chosen
      check strip.len == 1 and strip[0].agentSession and strip[0].closable
      check view.shown
      check view.title.startsWith("window probe")
      check view.facts.anyIt(it.label == "State" and it.value.len > 0)
      check view.facts.anyIt(it.label == "Session" and it.value == chosen)
      check itemOpened.full == "1 Agent Harbor session"
      check lay.segOf(gtTab, 0).rect.w > 0
      check lay.segOf(gtTabClose, 0).rect.w > 0
      check lay.agentHarborText == "1 Agent Harbor session"
      check closed
      check tabs.agentTabIndex(chosen) == -1
      check w.source.strip.tabs.len == 0
      check w.topBarItem.full == "2 Agent Harbor sessions"

  test "in Edit mode the editor's tab returns to the editor and keeps the session's tab (D91)":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      discard server.createSessions(["edit probe"])
      let w = server.windowOver()
      defer: w.close()
      let app = newHeadlessApp()
      var tabs = initWelcomeTabs()
      discard w.tickUntil(tabs, proc(): bool = w.source.listedCount == 1)
      let chosen = w.sessionsMenu.entries[0].value
      discard w.openSession(tabs, chosen)
      let strip = app.stripTabsOf(tabs, editorTitle = "main.nim")
      # The editor's tab, pressed: the window shows the editor again.
      let ref0 = app.stripTabAt(tabs, 0, editorTitle = "main.nim")
      w.activateStripTab(tabs, ref0)
      let back = app.stripTabsOf(tabs, editorTitle = "main.nim")
      let viewBack = w.shownView(tabs)
      # And the session's tab again.
      w.activateStripTab(tabs, app.stripTabAt(tabs, 1, editorTitle = "main.nim"))
      let viewAgain = w.shownView(tabs)
      check strip.len == 2
      check strip[0].label == "main.nim" and not strip[0].closable
      check strip[1].agentSession and strip[1].active
      check ref0.isEditor
      check back[0].active and not back[1].active
      check tabs.tabs.len == 1
      check not viewBack.shown
      check viewAgain.shown

  test "with no Agent Harbor server the window has no item and no session list":
    let w = newAgentHarborWindow(newAgentHarborSource(
      AgentHarborServerChoice(found: false)))
    var tabs = initWelcomeTabs()
    check not w.tick(tabs)
    check w.topBarItem.full == ""
    check w.topBarItem.short == ""
    check w.sessionsMenu.entries.len == 0
    check w.openSession(tabs, "s1").len > 0
    check tabs.tabs.len == 0
    check not w.shownView(tabs).shown
    w.close()
