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
## printed; the keys and the wheel's cases fail instead. Slice 3d's case (the
## last suite) needs no server; its header says why it reads a snapshot
## listing instead.
##
## The keys and the wheel (the terminal's rule, `headless_app/
## agent_harbor_activity_input`): while a session's tab is shown, a key
## resolves in its activity's scope through the window's router (the CUA
## base, GPUI's delivery), so Down moves the activity's focused line and F1
## still opens the window's palette; the wheel over the tab scrolls the
## activity (one notch up and the reader stops following).

import std/[json, monotimes, os, sequtils, strutils, times, unittest]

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
import ../app/edit_arm   # `GpuiDelivery`: the window's router's delivery
import viewmodel/keymap/[base_keymaps, context_keys, keymap_router,
                         editing_keymap]
import viewmodel/input/agent_harbor_activity_input
import test_support/agent_harbor_thin_fleet
import isonim/core/owner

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

proc waitForEnd(server: RealServer; id: string) =
  ## Until the session's history stops growing (a probe session ends within
  ## seconds, and may add a last `status` after its lifecycle completes).
  let reader = newHarborClient(server.baseUrl, nativeTransport(),
    apiKeyAuth(apiKey))
  var last = -1
  var still = 0
  let deadline = getMonoTime() + initDuration(seconds = 60)
  while getMonoTime() < deadline and still < 4:
    sleep(500)
    let now = reader.readEventHistoryJson(id, limit = 1)["total_count"].getInt()
    if now == last and now > 0: inc still else: still = 0
    last = now

template withShownActivity(body: untyped) =
  ## A real server with one ended probe session, its tab opened and shown,
  ## its activity loaded with more than one line: `w`, `tabs`, `timeline`.
  doAssert binary.len > 0, "no Agent Harbor server binary: `ah` is not on " &
    "PATH and AH_SERVER_BIN is unset"
  let server = startServer(binary, apiKey)
  defer: server.stop()
  let id = server.createSessions(["activity keys probe"])[0]
  server.waitForEnd(id)
  let w {.inject.} = server.windowOver()
  defer: w.close()
  var tabs {.inject.} = initWelcomeTabs()
  doAssert w.tickUntil(tabs, proc(): bool = w.source.listedCount == 1)
  doAssert w.openSession(tabs, id) == ""
  doAssert w.tickUntil(tabs, proc(): bool =
    let t = w.shownTimeline(tabs)
    not t.isNil and t.state.val == asReady and t.lines.len > 1)
  let timeline {.inject.} = w.shownTimeline(tabs)
  body

proc windowRouter(): KeymapRouter =
  initKeymapRouter(bkCua, GpuiDelivery)

suite "CTF-M3 GPUI: the shown session's activity takes the keys and the wheel":
  test "while a session's tab is shown the keys resolve in its activity":
    withShownActivity:
      let path = w.activityScopePath(tabs)
      w.activateStripTab(tabs, StripTabRef(isEditor: true))
      let editorPath = w.activityScopePath(tabs)
      check path == activityScopePath()
      check editorPath.len == 0

  test "Down moves the activity's focused line":
    withShownActivity:
      var router = windowRouter()
      let before = timeline.focus.val
      let res = router.route(SessionFacts(), w.activityScopePath(tabs),
                             nmNormal, "Down", 0)
      let ran = w.runActivityKey(tabs, res)
      check res.operation == "session-activity.focus-next"
      check ran
      check timeline.focus.val.len > 0
      check timeline.focus.val != before

  test "the window's palette key is left to the window":
    withShownActivity:
      var router = windowRouter()
      let res = router.route(SessionFacts(), w.activityScopePath(tabs),
                             nmNormal, "F1", 0)
      check res.operation == "palette.open-commands"
      check not w.runActivityKey(tabs, res)

  test "the wheel over the tab scrolls the activity":
    withShownActivity:
      let followingBefore = timeline.follow.val
      let scrolled = w.wheelActivity(tabs, 1200, 800, -1)
      check followingBefore
      check scrolled
      check not timeline.follow.val

# CTF-M3 slice 3d: what the window's session list calls each session, and
# its order. The listing is the invented one every host's 3d test reads
# (`test_support/agent_harbor_thin_fleet`): prompts withheld, one session
# waiting for input. A real `ah server` cannot be made to withhold a prompt
# or to wait for input on demand, so the host source's strip loads from that
# listing through the viewmodels' snapshot source instead of its live one
# (the source is not ticked: it has no live source to pump). The glue that
# answers the window is the product's.
suite "CTF-M3 slice 3d GPUI: the window's session list":
  test "each session is called by the next thing known of it, needing input first, then running":
    var item: GAgentHarborItem
    var menu: ContextMenuModel
    createRoot proc(disposeRoot: proc()) =
      let strip = newSessionTabStripVM(newSnapshotDataSource(thinFleetSnapshot()),
                                       tabs = tsOpenedOnly)
      strip.load()
      let w = newAgentHarborWindow(AgentHarborSource(strip: strip))
      item = w.topBarItem
      menu = w.sessionsMenu
      strip.dispose()
      disposeRoot()
    check item.full == "5 Agent Harbor sessions"
    check menu.kind == cmkAgentHarborSessions
    check menu.entries.mapIt(it.label) == @ThinFleetLabelsInListOrder
    check menu.entries.mapIt(it.value) == @ThinFleetIdsInListOrder
