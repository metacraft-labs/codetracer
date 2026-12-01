## gpui/host/agent_harbor_session_composers.nim -- CTF-M13 (b): the composers
## of the GPUI window's opened Agent Harbor session tabs.
##
## One `SessionComposerVM` per opened session, kept while the window runs, so
## a session's typed instruction and the state of its last Send and Stop
## survive switching tabs; all of them share one `ActionTracker`, as the
## desktop's do (`ui/agent_harbor_session_composer`). They send through the
## window's live source (`AgentHarborSource.live`), the connected server's
## (no fleet server: `server` is ""). A different source (the window
## reconnected) starts them afresh.
##
## The held card: the window follows the server's inbox (an `InboxVM` over
## the same live source, which the window's `tick` pumps with everything
## else, sharing the composers' tracker), and the shown session's held item
## (`heldItemOf`: its question or permission gate) is drawn over its
## composer as that item's page (`InboxItemVM`). The page is made when the
## held item changes and disposed with it.

import std/tables
import nim_agents_isonim_viewmodels/agent_harbor/[data_source, action_tracker,
                                                  session_composer_vm, inbox_vm,
                                                  inbox_item_vm]
import nim_agents/agent_harbor/inbox
import ../../headless_app/agent_harbor_host
import ../../headless_app/welcome_tabs
import ./agent_harbor_window

type
  SessionComposers* = ref object
    source: AgentHarborDataSource
    tracker: ActionTracker
    composers: Table[string, SessionComposerVM]
    inbox: InboxVM            ## the source's inbox, followed once asked for
    heldId: string            ## the item `held` is the page of ("" for none)
    held: InboxItemVM

proc newSessionComposers*(): SessionComposers =
  SessionComposers(tracker: newActionTracker())

proc dropHeld(set: SessionComposers) =
  if not set.held.isNil: set.held.dispose()
  set.held = nil
  set.heldId = ""

proc follow(set: SessionComposers; source: AgentHarborDataSource) =
  ## Starts afresh over `source` when it is not the one followed: new
  ## composers, a new tracker, the inbox read again over it.
  if source == set.source: return
  set.dropHeld()
  if not set.inbox.isNil: set.inbox.dispose()
  set.source = source
  set.tracker = newActionTracker()
  set.composers.clear()
  set.inbox = newInboxVM(source, tracker = set.tracker)
  set.inbox.load()

proc composerOf*(set: SessionComposers; source: AgentHarborDataSource;
                 sessionId: string): SessionComposerVM =
  ## The composer of the session `sessionId` over `source`, made the first
  ## time it is asked for; nil with no source, session or set.
  if set.isNil or source.isNil or sessionId.len == 0: return nil
  set.follow(source)
  result = set.composers.getOrDefault(sessionId)
  if result.isNil:
    result = newSessionComposerVM(source, sessionId, tracker = set.tracker)
    set.composers[sessionId] = result

proc shownComposer*(set: SessionComposers; w: AgentHarborWindow;
                    tabs: WelcomeTabs): SessionComposerVM =
  ## The composer of the shown Agent Harbor session's tab, nil while no such
  ## tab is shown.
  if w.isNil or w.source.isNil or w.source.live.isNil: return nil
  if not w.shownView(tabs).shown: return nil
  set.composerOf(w.source.live, tabs.shownTab.agentSessionId)

proc heldPageOf*(set: SessionComposers; source: AgentHarborDataSource;
                 sessionId: string): InboxItemVM =
  ## The page of the inbox item that holds the session `sessionId` over
  ## `source` (its question or permission gate), loaded; nil while none
  ## does. A page is kept while the same item holds the session.
  if set.isNil or source.isNil or sessionId.len == 0: return nil
  set.follow(source)
  let held = heldItemOf(set.inbox, "", sessionId)
  if not held.found:
    set.dropHeld()
    return nil
  if held.item.id != set.heldId:
    set.dropHeld()
    set.held = newInboxItemVM(source, InboxItemRef(server: "", id: held.item.id),
                              sessionId, tracker = set.tracker)
    set.held.load()
    set.heldId = held.item.id
  set.held

proc shownHeld*(set: SessionComposers; w: AgentHarborWindow;
                tabs: WelcomeTabs): InboxItemVM =
  ## The held item's page of the shown Agent Harbor session's tab, nil while
  ## none (or no such tab).
  if w.isNil or w.source.isNil or w.source.live.isNil: return nil
  if not w.shownView(tabs).shown: return nil
  set.heldPageOf(w.source.live, tabs.shownTab.agentSessionId)
