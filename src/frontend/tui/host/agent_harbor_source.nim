## tui/host/agent_harbor_source.nim -- the terminal's Agent Harbor fleet.
##
## The host half shared by every native front-end is
## `headless_app/agent_harbor_host` (the server, its live source, the session
## strip, the session list, what a session's tab shows). This module is the
## terminal's: how its top bar's item is worded (`itemLabel`,
## `itemShortLabel`), the hooks it installs on the app (`wireAgentHarbor`) and
## the turn of its loop (`tickAgentHarbor`).

import ../../headless_app/[agent_harbor_host, pane_clicks, welcome_tabs]
import ../app/[agent_harbor_hooks, runtime, tui_app]
import ../app/views/agent_session_view
import isonim/core/signals
import nim_agents_isonim_viewmodels

export agent_harbor_host

proc itemWords(source: AgentHarborSource): tuple[full, short: string] =
  if source.isClosed: return ("", "")
  terminalItemWords(source.listedCount, source.unavailable)

proc itemLabel*(source: AgentHarborSource): string =
  ## What the top bar's Agent Harbor item says: `[N Agent Harbor sessions]`
  ## while sessions wait in the list, `[Agent Harbor unavailable]` when the
  ## server refused or could not be read, "" otherwise (nothing is drawn).
  ## The words are every front-end's (`headless_app/agent_harbor_words`).
  source.itemWords.full

proc itemShortLabel*(source: AgentHarborSource): string =
  ## The item's short form, for a top bar with no room for `itemLabel`:
  ## `[N AH]`, `[AH off]` when the server refused, "" otherwise.
  source.itemWords.short

proc wireAgentHarbor*(rt: TuiRuntime; source: AgentHarborSource) =
  ## Installs the source's hooks on the app (the session list menu, opening
  ## and closing a session's tab, what a tab shows). With no source the
  ## hooks stay nil and the terminal draws nothing of Agent Harbor.
  if source.isNil: return
  let rtRef = rt
  rt.app.agentHarbor = AgentHarborHooks(
    menu: proc(): ContextMenuModel = source.sessionsMenu(),
    open: proc(id: string): string =
      if source.isClosed: return "the Agent Harbor source is closed"
      discard source.strip.openSession(id)
      for tab in source.strip.tabs:
        if tab.id == id:
          var outcome = RuntimeOutcome()
          rtRef.openAgentSessionTab(id, tab.title, tab.tooltip, outcome)
          return ""
      "the Agent Harbor session " & id & " is not listed",
    close: proc(id: string): bool =
      not source.isClosed and source.strip.close(id),
    view: proc(id: string): AgentSessionView = source.viewOf(id))

proc tickAgentHarbor*(rt: TuiRuntime; source: AgentHarborSource): bool =
  ## One turn of the terminal's loop: delivers what the live source read,
  ## publishes the top bar's item, and keeps the Agent Harbor tabs in step
  ## with the strip. True when the screen changed.
  if source.isNil: return false
  result = source.tick()
  let item = source.itemLabel
  let short = source.itemShortLabel
  if item != rt.app.agentHarborItem or short != rt.app.agentHarborItemShort:
    rt.app.agentHarborItem = item
    rt.app.agentHarborItemShort = short
    result = true
  var outcome = RuntimeOutcome()
  rt.syncAgentSessionTabs(source.tabInfos, outcome)
  if outcome.repaint: result = true
