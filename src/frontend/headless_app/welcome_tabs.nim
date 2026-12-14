## headless_app/welcome_tabs.nim — PLAT-51 deliverable 8: THE TABS A "+"
## OPENS, beside the session tabs, on the terminal and in the GPUI window.
##
## Multi-Window-Tab-Management.md rule 3: the "+" opens a new tab showing the
## Welcome Screen; choosing an option turns that tab into the session it
## starts. A `HeadlessApp` slot is a REPLAY session over a backend
## (`openSession` refuses one without), so a tab that is not yet a session —
## or that became an Edit-mode session over a folder, which has no engine —
## is kept here, and the strip is the slots' tabs followed by these
## (`stripTabsOf`). A tab that becomes a replay leaves this list: the host
## opens the recording as an ordinary slot and closes the welcome tab it came
## from (`closeWelcomeTab`), so the strip shows it where the session is.
##
## An opened Agent Harbor session is kept here too, as a tab of its own kind
## (`wtkAgentSession`: an agent session with no trace; manager decision D88,
## 2026-11-27). Which sessions are open is the Agent Harbor strip's
## (`SessionTabStripVM`'s opened tabs): the host opens a session there and
## here together, and `syncAgentSessionTabs` keeps these tabs in step with
## it, so a session the server removed loses its tab.
##
## Both native front-ends render `stripTabsOf` and resolve a click through
## `stripTabAt`, so the strip and the hit-test cannot disagree about which
## tab is which. Pure: no renderer, no session.

import std/strutils

import ./headless_app
import ./session_tabs

export session_tabs

type
  WelcomeTabKind* = enum
    wtkWelcome = "welcome"
      ## Still the Welcome Screen.
    wtkFolder = "folder"
      ## Turned into an Edit-mode session over `folder` (Open folder).
    wtkAgentSession = "agent-session"
      ## An opened Agent Harbor session, `agentSessionId`.

  WelcomeTab* = object
    serial*: int
      ## Stable for the tab's life: what a host keys its per-tab state by.
    kind*: WelcomeTabKind
    folder*: string
    agentSessionId*: string
    agentTitle*: string
    agentTooltip*: string

  AgentTabInfo* = object
    ## One opened Agent Harbor session, as the host reads it from the strip.
    id*: string
    title*: string
    tooltip*: string

  WelcomeTabs* = object
    tabs*: seq[WelcomeTab]
    active*: int
      ## Index into `tabs` of the tab shown, or -1 when a SESSION tab is.
    nextSerial*: int

  StripTabRef* = object
    ## What a strip index stands for.
    isEditor*: bool
      ## The editor's own tab (Edit mode with Agent Harbor tabs open, D91).
    isWelcome*: bool
    sessionIndex*: int
      ## Into `app.tabsOf()`, when not a welcome tab.
    welcomeIndex*: int
      ## Into `WelcomeTabs.tabs`, when one.

const
  WelcomeTabTitle* = "Welcome"
    ## A new tab's label until it becomes a session (the desktop's new tab
    ## shows its welcome screen under the product's name).

func initWelcomeTabs*(): WelcomeTabs =
  WelcomeTabs(tabs: @[], active: -1, nextSerial: 1)

func welcomeShown*(w: WelcomeTabs): bool =
  ## A welcome (or folder) tab is the one shown, not a session tab.
  w.active >= 0 and w.active < w.tabs.len

func shownTab*(w: WelcomeTabs): WelcomeTab =
  if w.welcomeShown: w.tabs[w.active] else: WelcomeTab()

proc addWelcomeTab*(w: var WelcomeTabs): int =
  ## The "+": a new Welcome tab, appended and shown. Answers its index.
  w.tabs.add WelcomeTab(serial: w.nextSerial, kind: wtkWelcome)
  inc w.nextSerial
  w.active = w.tabs.high
  w.active

proc closeWelcomeTab*(w: var WelcomeTabs; index: int) =
  ## Remove tab `index` (closed, or turned into a replay slot). When it was
  ## the one shown, the session tabs are shown again.
  if index < 0 or index >= w.tabs.len:
    return
  w.tabs.delete(index)
  if w.active == index:
    w.active = -1
  elif w.active > index:
    dec w.active

proc turnIntoFolder*(w: var WelcomeTabs; index: int; folder: string) =
  ## Open folder: the tab becomes an Edit-mode session over `folder`.
  if index < 0 or index >= w.tabs.len:
    return
  w.tabs[index].kind = wtkFolder
  w.tabs[index].folder = folder

func agentTabIndex*(w: WelcomeTabs; id: string): int =
  ## The index of the agent session tab of `id`, -1 when it has none.
  for i, t in w.tabs:
    if t.kind == wtkAgentSession and t.agentSessionId == id: return i
  -1

proc openAgentSessionTab*(w: var WelcomeTabs; id, title, tooltip: string): int =
  ## Shows the tab of Agent Harbor session `id`, appending one when it has
  ## none. Answers its index.
  let at = w.agentTabIndex(id)
  if at >= 0:
    w.active = at
    return at
  w.tabs.add WelcomeTab(serial: w.nextSerial, kind: wtkAgentSession,
                        agentSessionId: id, agentTitle: title,
                        agentTooltip: tooltip)
  inc w.nextSerial
  w.active = w.tabs.high
  w.active

proc syncAgentSessionTabs*(w: var WelcomeTabs; opened: openArray[AgentTabInfo]) =
  ## Keeps the agent session tabs in step with the opened sessions: a tab
  ## whose session is not among them closes, and the others take their
  ## current title and tooltip. Welcome and folder tabs are untouched.
  var i = 0
  while i < w.tabs.len:
    if w.tabs[i].kind == wtkAgentSession:
      var found = -1
      for j, info in opened:
        if info.id == w.tabs[i].agentSessionId: found = j
      if found < 0:
        w.closeWelcomeTab(i)
        continue
      w.tabs[i].agentTitle = opened[found].title
      w.tabs[i].agentTooltip = opened[found].tooltip
    inc i

func folderTitle*(folder: string): string =
  var f = folder
  while f.len > 1 and f[^1] == '/':
    f.setLen(f.len - 1)
  let at = f.rfind('/')
  if at >= 0 and at < f.high: f[at + 1 .. ^1] else: f

func holdsAgentSessionTab*(w: WelcomeTabs): bool =
  for t in w.tabs:
    if t.kind == wtkAgentSession: return true
  false

func editorTabShown(w: WelcomeTabs; editorTitle: string): bool =
  editorTitle.len > 0 and w.holdsAgentSessionTab

proc stripTabsOf*(app: HeadlessApp; w: WelcomeTabs;
                  editorTitle = ""): seq[SessionTabView] =
  ## The whole strip: the session tabs (`tabsOf`), then the welcome and
  ## folder tabs. While one of those is shown no session tab is active;
  ## every tab may be closed when there are several.
  ##
  ## `editorTitle` is the editor's tab (manager decision D91, Edit mode):
  ## while the strip holds an Agent Harbor tab, a front-end in Edit mode
  ## passes the open file's name (or "Editor"), and the strip starts with
  ## the editor's own tab, active while no other tab is shown and never
  ## closable, so the editor can be returned to without closing the Agent
  ## Harbor tab. "" leaves the strip as it was.
  if w.editorTabShown(editorTitle):
    result.add SessionTabView(id: HeadlessSessionId(-1_000_000),
      title: editorTitle, label: editorTitle, tooltip: editorTitle,
      active: not w.welcomeShown, closable: false)
  result.add app.tabsOf()
  let shown = w.welcomeShown
  let first = if w.editorTabShown(editorTitle): 1 else: 0
  if shown:
    for t in result.mitems:
      t.active = false
  let total = result.len + w.tabs.len
  for i, t in result.mpairs:
    t.closable = i >= first and total > 1
  for i, t in w.tabs:
    let title = case t.kind
                of wtkFolder: folderTitle(t.folder)
                of wtkAgentSession: t.agentTitle
                of wtkWelcome: WelcomeTabTitle
    let tooltip = case t.kind
                  of wtkFolder: t.folder
                  of wtkAgentSession: t.agentTooltip
                  of wtkWelcome: WelcomeTabTitle
    let agent = t.kind == wtkAgentSession
    result.add SessionTabView(id: HeadlessSessionId(-1 - i), title: title,
                              active: shown and w.active == i,
                              label: title, tooltip: tooltip,
                              closable: total > 1 or agent,
                              agentSession: agent)

proc stripTabAt*(app: HeadlessApp; w: WelcomeTabs; index: int;
                 editorTitle = ""): StripTabRef =
  ## Strip index `index` -> the editor's tab, a session tab or a welcome
  ## tab, for the strip `stripTabsOf` draws with the same `editorTitle`.
  var index = index
  if w.editorTabShown(editorTitle):
    if index == 0:
      return StripTabRef(isEditor: true, sessionIndex: -1, welcomeIndex: -1)
    dec index
  let sessions = app.tabsOf().len
  if index < sessions:
    StripTabRef(isWelcome: false, sessionIndex: index, welcomeIndex: -1)
  else:
    StripTabRef(isWelcome: true, sessionIndex: -1,
                welcomeIndex: index - sessions)
