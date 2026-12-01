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
## The window holds no inbox yet, so its tab draws the composer without the
## held question or permission card the desktop draws above it.

import std/tables
import nim_agents_isonim_viewmodels/agent_harbor/[data_source, action_tracker,
                                                  session_composer_vm]
import ../../headless_app/agent_harbor_host
import ../../headless_app/welcome_tabs
import ./agent_harbor_window

type
  SessionComposers* = ref object
    source: AgentHarborDataSource
    tracker: ActionTracker
    composers: Table[string, SessionComposerVM]

proc newSessionComposers*(): SessionComposers =
  SessionComposers(tracker: newActionTracker())

proc composerOf*(set: SessionComposers; source: AgentHarborDataSource;
                 sessionId: string): SessionComposerVM =
  ## The composer of the session `sessionId` over `source`, made the first
  ## time it is asked for; nil with no source, session or set.
  if set.isNil or source.isNil or sessionId.len == 0: return nil
  if source != set.source:
    set.source = source
    set.tracker = newActionTracker()
    set.composers.clear()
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
