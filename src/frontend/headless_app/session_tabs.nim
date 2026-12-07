## headless_app/session_tabs.nim — PLAT-48 deliverable 3. THE SESSION TAB
## STRIP OVER `HeadlessApp`'S SLOTS.
##
## Layout-ViewModel §8 item 5 named the gap: `HeadlessApp` holds several
## sessions and knows which is active, the terminal had a `SessionTab` type
## for its header, and nothing drove a strip. This module is the strip's
## logical state — the tabs, their titles, which is active — and its four
## operations: activate, close, reorder, and step to the next / previous tab.
## It DERIVES the tabs from the slots every time it is asked rather than
## keeping a list of its own, so the strip and the application cannot
## disagree about which sessions exist; the terminal's header and GPUI's top
## bar both render `tabsOf`.
##
## Which tabs are SCROLLED into view when the strip is too narrow is the
## renderer's (it is a measurement); `scrollToShow` below is the one rule
## both renderers use to keep the active tab visible.

import std/options

import codetracer_embed   # the store's agent sessions (`AgentSessionsState`)
import nim_agents_isonim_viewmodels/agent_harbor/progress_pie

import ./headless_app
import ./context_menu_model

type
  SessionTabAgent* = object
    ## PLAT-49 part B (finding 7): THE AGENT RUNNING IN A TAB, if any — the
    ## spec's progress indicator for a tab whose session has an agent task
    ## (Agentic-Coding-Integration.milestones.org: "The caption/tab area shows
    ## live agent progress as completed/total milestones"; DeepReview
    ## Agentic-Coding-Integration.md §3.1: agent icon, task name, milestone
    ## counter, progress bar, percentage; §3.2's states).
    present*: bool
      ## The session has an agent task at all.
    running*: bool
      ## It is connecting or working — the indicator animates, the tooltip
      ## says so.
    lifecycle*: AgentServiceLifecycle
    task*: string
      ## The task's name (`AgentServiceSessionEntry.title`).
    completed*, total*: int
      ## Milestones done, and in all (0 when the agent declared none).

  SessionSubTabKind* = enum
    sstkMain = "main"
    sstkMacro = "macro"
    sstkStaticBlock = "static-block"
    sstkConstant = "constant"
    sstkTest = "test"
    sstkTrace = "trace"

  SessionSubTabState* = enum
    sstsReady = "ready"
    sstsLoading = "loading"
    sstsFailed = "failed"

  SessionSubTabDisplayMode* = enum
    ## Adaptive sub-tab display mode: descriptive labels when the strip has
    ## horizontal room, compact 1-based numbers with tooltips when tight.
    sstdmExpanded = "expanded"
    sstdmCompact = "compact"

  SessionSubTabView* = object
    ## One numbered trace sub-tab inside a same-workspace session tab
    ## (Multi-Window-Tab-Management.md §"Same-workspace trace sub-tabs and
    ## calm in-place loading").
    id*: string
    number*: int
    label*: string
    tooltip*: string
    kind*: SessionSubTabKind
    state*: SessionSubTabState
    sessionId*: HeadlessSessionId
    active*: bool

  SessionTabView* = object
    id*: HeadlessSessionId
    title*: string
    active*: bool
    label*: string
      ## What the tab shows in words: its title (`tabLabelOf`). The agent's
      ## state and its milestones are the tab's progress pie (`pieOf`), and
      ## `completed/total` is in the tooltip.
    tooltip*: string
      ## What hovering the tab says: the session's full title, and with an
      ## agent in it the task, its state and its progress
      ## (`agentTooltipText`).
    closable*: bool
      ## Draw a close control: the desktop's `.session-tab-close`, present
      ## only while there are several tabs (`multiSession`).
    agent*: SessionTabAgent
    agentSession*: bool
      ## CTF-M3: an opened Agent Harbor session's tab (`welcome_tabs`
      ## `wtkAgentSession`), not a replay. Always closable: closing it only
      ## sends the session back to the session list.
    subTabs*: seq[SessionSubTabView]
      ## Same-workspace trace sub-tabs (`1`, `2`, …) attached to this workspace
      ## tab. Empty when the workspace has only a single trace.

const
  SessionTabCloseGlyph* = "×"
  NewSessionTabGlyph* = "+"
    ## PLAT-49 part B: the strip's add control — the desktop's
    ## `.session-tab-add`, shown whether there are tabs or not
    ## (Multi-Window-Tab-Management.md, Tab Behavior rule 3: '"+" opens a new
    ## empty tab (for loading a new trace)').
  NewSessionTabTitle* = "New tab"
    ## Its tooltip, the desktop's (`isonim_session_tabs_view
    ## .SessionTabAddTitle`).

func agentRunning(l: AgentServiceLifecycle): bool =
  l in {aslConnecting, aslRunning}

func progressPercent*(a: SessionTabAgent): int =
  ## Whole percent of the milestones done; 0 when there are none.
  if a.total <= 0: 0 else: (100 * a.completed) div a.total

func agentStateText*(l: AgentServiceLifecycle): string =
  case l
  of aslDisconnected: "disconnected"
  of aslConnecting: "starting"
  of aslRunning: "working"
  of aslCompleted: "completed"
  of aslCancelled: "cancelled"
  of aslError: "failed"

func agentProgressText*(a: SessionTabAgent): string =
  ## `13/24 milestones (54%)`, or "" when the agent declared no milestones.
  if a.total <= 0: ""
  else: $a.completed & "/" & $a.total & " milestones (" &
        $a.progressPercent & "%)"

func agentTooltipText*(title: string; a: SessionTabAgent): string =
  ## A tab's tooltip: its title, then — with an agent in the session — "agent
  ## <state>: <task> — <progress>".
  result = title
  if not a.present:
    return
  result.add " — agent " & agentStateText(a.lifecycle)
  if a.task.len > 0:
    result.add ": " & a.task
  let p = agentProgressText(a)
  if p.len > 0:
    result.add " — " & p

func pieRoleOf*(l: AgentServiceLifecycle): PieRole =
  ## The colour family of the agent tab's progress pie, in the roles the
  ## Agent Harbor pies use (`progress_pie.PieRole`), so CodeTracer's own
  ## agent reads like any other session:
  ## - starting or working is running: success;
  ## - failed is error;
  ## - completed and cancelled have ended: ended, grey;
  ## - disconnected is not working and has not ended: idle.
  ## No lifecycle waits for the reader, so none maps to warning.
  case l
  of aslConnecting, aslRunning: prSuccess
  of aslError: prError
  of aslCompleted, aslCancelled: prEnded
  of aslDisconnected: prIdle

func pieOf*(a: SessionTabAgent): Option[ProgressPie] =
  ## The progress pie of the agent working in a tab: its lifecycle's role
  ## (`pieRoleOf`) and its milestones, completed of total. An agent that
  ## declared no milestones has unknown progress (the pie's ring and dot,
  ## never 0 %). The accessible name is built once here, from the state word
  ## the tooltip uses (`agentStateText`): `working, 13 of 24 milestones,
  ## 54%`. A tab with no agent draws no pie: `none`. GPUI's top bar and the
  ## terminal's top bar both draw this pie, so neither decides the role or
  ## the words itself. (The web's caption indicator draws its progress
  ## state's pie instead, `caption_bar_progress.captionPieOf`.)
  if not a.present:
    return none(ProgressPie)
  some(progressPie(pieRoleOf(a.lifecycle), agentStateText(a.lifecycle),
                   a.completed, a.total, puMilestones))

proc agentOf*(state: AgentSessionsState): SessionTabAgent =
  ## The agent a session's tab reports: the store's active agent session,
  ## else the first running one, else the first.
  if state.sessions.len == 0:
    return
  var pick = -1
  for i, e in state.sessions:
    if e.tabId.len > 0 and e.tabId == state.activeTabId:
      pick = i
  if pick < 0:
    for i, e in state.sessions:
      if agentRunning(e.lifecycle):
        pick = i
        break
  if pick < 0:
    pick = 0
  let e = state.sessions[pick]
  SessionTabAgent(present: true, running: agentRunning(e.lifecycle),
                  lifecycle: e.lifecycle,
                  task: (if e.title.len > 0: e.title else: e.prompt),
                  completed: e.milestonesCompleted,
                  total: e.milestonesTotal)

func tabLabelOf*(title: string): string =
  ## The tab's text: its title alone. The agent working in the session is
  ## drawn as the tab's progress pie (`pieOf`), so nothing of it is printed
  ## on the tab: its `completed/total` is in the tooltip
  ## (`agentTooltipText`) and in the pie's accessible name.
  title

proc tabsOf*(app: HeadlessApp): seq[SessionTabView] =
  ## Every session, in strip order, with its title, whether it is active, and
  ## (PLAT-49 part B) its label, tooltip, close control and agent.
  if app.isNil:
    return
  let ids = app.slotIds()
  for id in ids:
    let s = app.slot(id)
    if s.isNil:
      continue
    let title = if s.title.len > 0: s.title else: $id
    var agent = SessionTabAgent()
    if not s.session.isNil and not s.session.store.isNil:
      agent = agentOf(s.session.store.agentSessions.val)
    result.add SessionTabView(id: id, title: title,
                              active: id == app.activeSessionId(),
                              label: tabLabelOf(title),
                              tooltip: agentTooltipText(title, agent),
                              closable: ids.len > 1,
                              agent: agent)

proc activeTabIndex*(app: HeadlessApp): int =
  for i, t in app.tabsOf():
    if t.active:
      return i
  -1

proc activateTab*(app: HeadlessApp; index: int): bool =
  let tabs = app.tabsOf()
  if index < 0 or index >= tabs.len or tabs[index].active:
    return false
  app.activate(tabs[index].id)

proc stepTab*(app: HeadlessApp; delta: int): bool =
  ## The next (`delta > 0`) or previous tab, wrapping — a strip with one tab
  ## does nothing.
  let tabs = app.tabsOf()
  if tabs.len < 2:
    return false
  let at = max(0, app.activeTabIndex())
  app.activateTab((at + delta + tabs.len) mod tabs.len)

proc closeTab*(app: HeadlessApp; index: int;
               disconnectBackend = true): bool =
  let tabs = app.tabsOf()
  if index < 0 or index >= tabs.len:
    return false
  app.closeSession(tabs[index].id, disconnectBackend)

proc moveTab*(app: HeadlessApp; index, toIndex: int): bool =
  let tabs = app.tabsOf()
  if index < 0 or index >= tabs.len:
    return false
  app.moveSlot(tabs[index].id, toIndex)

func scrollToShow*(widths: seq[int]; active, budget, current: int): int =
  ## The first tab to draw so that the ACTIVE tab is inside `budget` cells or
  ## pixels, starting from the current first tab `current` — the strip
  ## scrolls only as far as it must. `widths` are the tabs' extents.
  if widths.len == 0 or active < 0:
    return 0
  var first = max(0, min(current, widths.high))
  if active < first:
    return active
  while first < active:
    var used = 0
    for i in first .. active:
      used += widths[i]
    if used <= budget:
      break
    inc first
  first

proc overflowMenuOf*(tabs: openArray[SessionTabView];
                     hidden: openArray[int]): ContextMenuModel =
  ## CTF-M3 4e: the caption strip's `+N` menu, the tabs its chip hides
  ## (`hidden`, the fit's `popup`), in strip order: one entry per tab, called
  ## by what the tab says (`label`, else its title) with the agent's state as
  ## its hint, carrying the tab's index as its value. Choosing one shows that
  ## tab (`caActivateSessionTab`, `session-tabs.activate`). GPUI and the
  ## terminal open the same menu, the web the same entries in its own.
  result = ContextMenuModel(kind: cmkSessionTabsOverflow)
  for i in hidden:
    if i notin 0 ..< tabs.len: continue
    let t = tabs[i]
    result.entries.add ContextMenuEntry(
      label: (if t.label.len > 0: t.label else: t.title),
      hint: (if t.agent.present: agentStateText(t.agent.lifecycle) else: ""),
      action: caActivateSessionTab, enabled: true, carriesValue: true,
      value: $i)
