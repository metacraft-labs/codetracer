## gpui/host/agent_harbor_window.nim -- the GPUI window's Agent Harbor
## sessions (CTF-M3; manager decisions D88, one strip, and D91, the editor's
## tab while Agent Harbor tabs are open; operator decision 2026-11-26, only
## sessions the operator opens get a tab).
##
## What the window asks of CodeTracer's Agent Harbor host
## (`headless_app/agent_harbor_host`), kept apart from the window's renderer
## so it can be driven without one: what the caption bar's item says
## (`topBarItem`), the session list the item opens (`sessionsMenu`), what
## choosing a session does (`openSession`: its tab is added to the welcome
## tabs and shown), what pressing a strip tab does (`activateStripTab`: the
## editor's tab shows the editor again and keeps the session tabs), what
## closing a session's tab does (`closeSessionTab`: the session goes back to
## the list; nothing is stopped), what the shown tab draws (`shownView`), and
## the turn of the window's loop (`tick`). The window (`main.nim`) draws what
## these answer and routes its presses to them.
##
## The shown session's activity takes the keys and the wheel by the
## terminal's rule (`viewmodel/input/agent_harbor_activity_input`): while its
## tab is shown, a key resolves in the `sessionActivity` scope
## (`activityScopePath`), the activity's own table first and the window's
## after it, and an operation of the timeline runs on it (`runActivityKey`);
## the wheel over the tab scrolls it (`wheelActivity`); a press on one of
## its elements is resolved in the same scope, a user's row first, and runs
## on the element's target (`pressActivity`).
##
## A session's tab shows its activity or its changes (`shownPart`,
## `agent_harbor_session_parts`). While it shows the changes, the keys
## resolve in the `changes` scope and run on the Changes panel, the page keys
## and the wheel scroll it, and `c`, or a press on `Activity`, shows the
## activity again.
##
## The same source feeds the operator's inbox (CTF-M7 slice 4b): the caption
## bar's inbox group (`inboxGroup`), Next and Previous (`stepInbox`: the step
## switches at once and opens the item's session tab), and a step another
## front-end takes on the same cursor, which `tick` follows by opening that
## session's tab too.
##
## The item is worded for a window: `2 Agent Harbor sessions`, short
## `2 AH`; `Agent Harbor unavailable`, short `AH off`, when the server
## refused or could not be read; nothing while no session waits in the list.
##
## An agent's approval request decided only in Agent Harbor offers `Open in
## Agent Harbor`, on its inbox page and the session tab's held card, where
## the window can open Agent Harbor's link (`windowOpenInAgentHarbor`: the
## native platform for a window, with a handler for the scheme registered);
## elsewhere its link is shown alone.

import std/tables

import ../../headless_app/[agent_harbor_host, pane_clicks, welcome_tabs]
import ../../viewmodel/input/agent_harbor_activity_input
import ../../viewmodel/keymap/editing_keymap
import ../../viewmodel/input/element_press
import ../agent_harbor/[ah_agent_session_tab, ah_session_activity]
from ../agent_harbor/ah_changes_inbox_parts import P3Scroll, scrollBy, pagePxOf, BodyLinePx
from ../../viewmodel/views/agent_harbor_changes_inbox_words import
  AgentHarborChangesContext, ChangesOperations, ChangesPageDownOperation,
  ChangesPageUpOperation, runChangesOperation
from ../agent_harbor/ah_changes_panel import ChangesRegionKey
import ../window_top_bar
import ../../viewmodel/viewmodels/agent_harbor_sessions_bar_words
import nim_agents_isonim_viewmodels
from ../../viewmodel/platform/platform import openAgentHarborAction
import ../../viewmodel/host/desktop_native

export agent_harbor_host, LinkEnv, processEnv

proc windowOpenInAgentHarbor*(env = processEnv()): proc(sessionId: string) =
  ## The action of the window's `Open in Agent Harbor`: the native platform's
  ## for a window (`nsWindow`; a window is a graphical session), nil where
  ## the operating system has no handler for `agent-harbor://`, so the cards
  ## draw the link alone. Asks the operating system once, here.
  newDesktopNativePlatform(nsWindow, env).openAgentHarborAction

type
  AgentHarborWindow* = ref object
    source*: AgentHarborSource
      ## Nil when CodeTracer found no Agent Harbor server.
    changesScrolls: Table[string, P3Scroll]
      ## Where each session's Changes panel is scrolled to, by session id,
      ## while its tab is open.

proc newAgentHarborWindow*(source: AgentHarborSource): AgentHarborWindow =
  AgentHarborWindow(source: source)

proc topBarItem*(w: AgentHarborWindow): GAgentHarborItem =
  ## The caption bar's item: empty (nothing drawn) with no server and while
  ## no listed session waits without a tab. The words are every
  ## front-end's (`headless_app/agent_harbor_words`).
  if w.isNil or w.source.isNil or w.source.isClosed: return
  let words = agentHarborItemWords(w.source.listedCount, w.source.unavailable)
  GAgentHarborItem(full: words.full, short: words.short)

proc sessionsMenu*(w: AgentHarborWindow): ContextMenuModel =
  ## The session list the item opens (empty with no server).
  if w.isNil or w.source.isNil:
    return ContextMenuModel(kind: cmkAgentHarborSessions)
  w.source.sessionsMenu()

proc openSession*(w: AgentHarborWindow; tabs: var WelcomeTabs;
                  id: string): string =
  ## Opens listed session `id` as a tab and shows it; "" when it did, else
  ## why not.
  if w.isNil or w.source.isNil: return "no Agent Harbor server"
  discard w.source.strip.openSession(id)
  for tab in w.source.strip.tabs:
    if tab.id == id:
      discard tabs.openAgentSessionTab(id, tab.title, tab.tooltip)
      return ""
  "the Agent Harbor session " & id & " is not listed"

proc inboxGroup*(w: AgentHarborWindow): GInboxGroup =
  ## The caption bar's inbox group (CTF-P1d step 8, D32): not shown with no
  ## server or while the inbox is not read yet. The state is every
  ## front-end's (`inboxGroupStateOf`).
  if w.isNil or w.source.isNil or w.source.isClosed or
      w.source.inbox.state.val != asReady:
    return
  let s = inboxGroupStateOf(w.source.inbox)
  GInboxGroup(shown: s.bellShown, badge: s.badge, prevEnabled: s.prevEnabled,
              nextEnabled: s.nextEnabled, autoOn: s.autoSwitchOn)

proc stepInbox*(w: AgentHarborWindow; tabs: var WelcomeTabs;
                next: bool): string =
  ## Next (or Previous) on the inbox: the step switches at once (the server is
  ## told behind it) and the item's session opens as a tab and is shown; ""
  ## when it stepped, else why not.
  if w.isNil or w.source.isNil: return "no Agent Harbor server"
  let why = w.source.stepInbox(next)
  if why.len > 0: return why
  let id = w.source.takeInboxRequest()
  if id.len == 0: "" else: w.openSession(tabs, id)

proc openRequested*(w: AgentHarborWindow; tabs: var WelcomeTabs): bool =
  ## Opens the session the inbox asked for since it last opened one (a row
  ## pressed in the bell's popover) as a tab and shows it; true when it did.
  if w.isNil or w.source.isNil: return false
  let id = w.source.takeInboxRequest()
  id.len > 0 and w.openSession(tabs, id) == ""

proc closeSessionTab*(w: AgentHarborWindow; tabs: var WelcomeTabs;
                      index: int): bool =
  ## Closes the Agent Harbor tab at welcome-tab `index`; its session goes
  ## back to the list and keeps running. False when that is not one.
  if index < 0 or index >= tabs.tabs.len or
      tabs.tabs[index].kind != wtkAgentSession:
    return false
  let id = tabs.tabs[index].agentSessionId
  if not w.isNil and not w.source.isNil:
    discard w.source.strip.close(id)
    w.changesScrolls.del(id)
  tabs.closeWelcomeTab(index)
  true

proc activateStripTab*(w: AgentHarborWindow; tabs: var WelcomeTabs;
                       at: StripTabRef) =
  ## A press on a strip tab that is the editor's own tab (D91: shows the
  ## editor and keeps the session tabs) or a welcome-kind tab (shows it).
  ## A replay slot's tab is the window's own business.
  if at.isEditor:
    tabs.active = -1
  elif at.isWelcome and at.welcomeIndex >= 0 and
      at.welcomeIndex < tabs.tabs.len:
    tabs.active = at.welcomeIndex

proc shownView*(w: AgentHarborWindow; tabs: WelcomeTabs): AgentSessionView =
  ## What the window's body shows for the shown tab: the Agent Harbor
  ## session's view while one is shown, else nothing (`shown` false).
  if w.isNil or w.source.isNil or not tabs.welcomeShown or
      tabs.shownTab.kind != wtkAgentSession:
    return
  w.source.viewOf(tabs.shownTab.agentSessionId)

proc shownTimeline*(w: AgentHarborWindow; tabs: WelcomeTabs): SessionTimelineVM =
  ## The shown Agent Harbor session's activity (its timeline), nil while no
  ## session's tab is shown or before its first tick.
  if w.isNil or w.source.isNil or not tabs.welcomeShown or
      tabs.shownTab.kind != wtkAgentSession:
    return nil
  w.source.timelineOf(tabs.shownTab.agentSessionId)

proc shownPart*(w: AgentHarborWindow; tabs: WelcomeTabs): SessionPart =
  ## The part the shown Agent Harbor session's tab shows.
  if w.shownView(tabs).shown: w.source.partOf(tabs.shownTab.agentSessionId)
  else: spActivity

proc shownChanges*(w: AgentHarborWindow; tabs: WelcomeTabs): ChangesVM =
  ## The shown session's changes while its tab shows them, else nil.
  if w.shownPart(tabs) == spChanges:
    w.source.changesOf(tabs.shownTab.agentSessionId)
  else: nil

proc shownChangesContext*(w: AgentHarborWindow; tabs: WelcomeTabs): AgentHarborChangesContext =
  ## What the shown session's Changes panel is told of its session.
  if w.shownPart(tabs) == spChanges:
    let session = w.source.changesSession(tabs.shownTab.agentSessionId)
    result = AgentHarborChangesContext(sessionLabel: session.title, ended: session.ended)

proc shownChangesScroll*(w: AgentHarborWindow; tabs: WelcomeTabs): P3Scroll =
  ## Where the shown session's Changes panel is scrolled to; nil while its
  ## tab does not show it.
  if w.shownPart(tabs) == spChanges:
    result = w.changesScrolls.mgetOrPut(tabs.shownTab.agentSessionId, P3Scroll())

proc showPart*(w: AgentHarborWindow; tabs: WelcomeTabs; part: SessionPart): bool =
  ## The shown session's tab shows `part`; true when that changed it.
  w.shownView(tabs).shown and
    w.source.showPart(tabs.shownTab.agentSessionId, part)

proc takeChangesRequest*(w: AgentHarborWindow; tabs: WelcomeTabs): string =
  ## Why what the shown session's Changes panel asked of the window was not
  ## done, once; "" for nothing (`agent_harbor_changes.takeRequest`).
  if w.shownPart(tabs) == spChanges:
    result = w.source.takeChangesRequest(tabs.shownTab.agentSessionId)

proc takeChangesFailure*(w: AgentHarborWindow): string =
  ## Why the last read of a session's changes failed, once
  ## (`agent_harbor_host.takeChangesFailure`).
  if w.isNil: "" else: w.source.takeChangesFailure()

proc activityScopePath*(w: AgentHarborWindow; tabs: WelcomeTabs): ScopePath =
  ## Where the window's keys resolve while an Agent Harbor session's tab is
  ## shown (its activity's scope, or its Changes panel's while the tab shows
  ## that); empty while none is.
  if not w.shownView(tabs).shown: @[]
  elif w.shownPart(tabs) == spChanges:
    @[element(ekWindow, "window"), pane(ChangesPanelScope)]
  else: activityScopePath()

proc scrollChanges(w: AgentHarborWindow; tabs: WelcomeTabs; deltaPx: int): bool =
  w.shownChangesScroll(tabs).scrollBy(ChangesRegionKey, deltaPx)

proc runActivityKey*(w: AgentHarborWindow; tabs: WelcomeTabs;
                     res: EditingResolution): bool =
  ## Runs a key's resolution on the shown session's activity when it is one
  ## of the timeline's operations, or on its changes when it is one of the
  ## Changes panel's and the tab shows them, or shows the tab's other part;
  ## false otherwise, and the window runs it.
  if res.kind == erOperation:
    if res.operation == ShowChangesOperation: return w.showPart(tabs, spChanges)
    if res.operation == ShowActivityOperation: return w.showPart(tabs, spActivity)
  if w.shownPart(tabs) == spChanges:
    if res.kind != erOperation or res.operation notin ChangesOperations: return false
    case res.operation
    of ChangesPageDownOperation, ChangesPageUpOperation:
      let page = w.shownChangesScroll(tabs).pagePxOf(ChangesRegionKey)
      discard w.scrollChanges(tabs, if res.operation == ChangesPageUpOperation: -page
                                    else: page)
    else: discard w.shownChanges(tabs).runChangesOperation(res.operation)
    return true
  w.shownTimeline(tabs).runActivityKey(res)

proc wheelActivity*(w: AgentHarborWindow; tabs: WelcomeTabs;
                    bodyWidthPx, bodyHeightPx, lines: int; footPx = 0): bool =
  ## The wheel over the shown session's tab, `bodyWidthPx` x `bodyHeightPx`
  ## (the window's body, as the tab is drawn in it), `lines` lines (negative:
  ## up): the activity scrolls, in the height the tab's foot (`footPx`, the
  ## held card and the composer) leaves it. A tab that shows its changes
  ## scrolls those, one of the panel's lines a line. False while neither is
  ## shown.
  if lines != 0 and w.shownPart(tabs) == spChanges:
    return w.scrollChanges(tabs, lines * BodyLinePx)
  let timeline = w.shownTimeline(tabs)
  if timeline.isNil or lines == 0: return false
  let size = w.shownView(tabs).activitySizeOf(bodyWidthPx, bodyHeightPx, footPx,
                                                PartSwitchPx)
  if size.widthPx <= 0: return false
  timeline.scrollSessionActivity(size.widthPx, size.heightPx, lines)
  true

proc pressActivity*(w: AgentHarborWindow; tabs: WelcomeTabs;
                    resolve: PressResolver; operation, target: string;
                    copy: proc(text: string) = nil): string =
  ## A press on an element of the shown session's activity that carries
  ## `operation` on `target`: resolved in the activity's scope through
  ## `resolve` (the window's pointer rows: a user's row first, else the
  ## operation the element carries) and run on the timeline; a Copy goes to
  ## `copy`. The operation run, "" when none was.
  w.shownTimeline(tabs).pressActivityElement(resolve, operation, target, copy)

proc tick*(w: AgentHarborWindow; tabs: var WelcomeTabs): bool =
  ## One turn of the window's loop: delivers what the live source read and
  ## keeps the Agent Harbor tabs in step with the strip (a session removed
  ## on the server, or retitled). True when the window must redraw.
  if w.isNil or w.source.isNil: return false
  result = w.source.tick()
  # A step another front-end took on the same cursor, followed here, opens
  # its session's tab as a step taken here does.
  let followed = w.source.takeInboxRequest()
  if followed.len > 0:
    discard w.openSession(tabs, followed)
    result = true
  let before = tabs
  tabs.syncAgentSessionTabs(w.source.tabInfos)
  var dropped: seq[string]
  for id in w.changesScrolls.keys:
    if tabs.agentTabIndex(id) < 0: dropped.add id
  for id in dropped: w.changesScrolls.del(id)
  if tabs != before: result = true

proc close*(w: AgentHarborWindow) =
  ## Stops the live source.
  if not w.isNil and not w.source.isNil:
    w.source.close()
