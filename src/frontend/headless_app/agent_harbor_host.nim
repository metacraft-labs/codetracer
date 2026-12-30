## headless_app/agent_harbor_host.nim -- CodeTracer's Agent Harbor fleet,
## for every native front-end (the terminal, the GPUI window).
##
## The host half of the Agent Harbor sessions a front-end shows: which server
## CodeTracer follows, a live data source over it, and the session strip that
## source feeds. The strip keeps the product's rule (operator decision
## 2026-11-26): a session gets a tab only when the operator opens it; every
## other session waits in the session list (`sessionsMenu`), which the top
## bar's item opens. What a session's tab shows is `viewOf`. How the item is
## worded, and how a press reaches `openSession`, is each front-end's.
##
## The same source feeds the operator's inbox (`inbox`, CTF-M7): Next and
## Previous walk the server's `default` cursor, switching at once from the
## targets the server handed ahead (`stepInbox`), and the session of the item
## they land on, or of one another front-end stepped to, is what
## `takeInboxRequest` hands the front-end to open as a tab.
##
## The server is, in order: `CODETRACER_AGENT_HARBOR_URL`, the configuration's
## `agentHarbor.baseUrl`, and the local Agent Harbor daemon's published
## endpoint. The first two are the server CodeTracer also starts agent
## sessions on, with their API key; the local daemon is called without one.
## With none of them a front-end has no Agent Harbor source and draws nothing
## of it.
##
## Each opened session's tab shows the session's activity, live: the host
## keeps one `SessionTimelineVM` per opened tab (`timelineOf`), as the
## desktop window does (`agent_harbor_timelines`), kept in step with the
## strip's tabs on every `tick`; a closed tab's live source stops following
## its session (`unfollowSession`).
##
## The live source's workers do the network; the front-end's loop calls
## `tick`, which delivers what they read on the loop's own thread and never
## blocks. Native only: the live source is.

import std/[os, strutils]

import isonim/core/[owner, signals]
import nim_agent_harbor
import ./[agent_harbor_changes, agent_harbor_strip_views, agent_harbor_timelines, agent_harbor_words,
         agent_session_model, pane_clicks, welcome_tabs]
import ../../common/[config, config_file_write]
import nim_agents_isonim_viewmodels
import nim_agents_isonim_viewmodels/agent_harbor/live_source
import nim_agents_isonim_viewmodels/agent_harbor/session_timeline_vm

export live_source, session_timeline_vm, agent_session_model,
       agent_harbor_strip_views, agent_harbor_changes

type
  ServerOrigin* = enum
    soNone = "none"
    soEnvironment = "environment"      ## `CODETRACER_AGENT_HARBOR_URL`
    soConfiguration = "configuration"  ## `agentHarbor.baseUrl`
    soLocalDaemon = "local daemon"     ## the daemon's published endpoint

  AgentHarborServerChoice* = object
    found*: bool
    baseUrl*: string
    apiKey*: string     ## "" to call without credentials
    origin*: ServerOrigin
    reason*: string     ## why none was found, "" when found

  AgentHarborSource* = ref object
    choice*: AgentHarborServerChoice
    live*: LiveDataSource
    strip*: SessionTabStripVM
    timelines: OpenedTimelines
      ## One per opened session's tab.
    changes: OpenedChanges
      ## One per opened session's tab that showed its changes.
    changesFailure: string
      ## Why the last read of a session's changes failed, until taken.
    inbox*: InboxVM
      ## The operator's inbox over the same live source, on the `default`
      ## cursor every front-end and device walks.
    inboxRequests: int
      ## `inbox.requests` when a front-end last took a request.
    disposeRoot: proc()
    closed: bool

proc chooseServer*(configBaseUrl, configApiKey: string;
                   env: EnvLookup = processEnv()): AgentHarborServerChoice =
  ## The server CodeTracer follows, from the environment, the configuration
  ## and the local daemon, in that order.
  let envUrl = env("CODETRACER_AGENT_HARBOR_URL")
  let envKey = env("CODETRACER_AGENT_HARBOR_API_KEY")
  if envUrl.len > 0:
    return AgentHarborServerChoice(found: true, baseUrl: envUrl,
      apiKey: (if envKey.len > 0: envKey else: configApiKey),
      origin: soEnvironment)
  if configBaseUrl.len > 0:
    return AgentHarborServerChoice(found: true, baseUrl: configBaseUrl,
      apiKey: (if envKey.len > 0: envKey else: configApiKey),
      origin: soConfiguration)
  let local = findLocalServer(env)
  if local.found:
    return AgentHarborServerChoice(found: true, baseUrl: local.baseUrl,
      origin: soLocalDaemon)
  AgentHarborServerChoice(found: false, origin: soNone, reason: local.reason)

proc configuredAgentHarbor*(): tuple[baseUrl, apiKey: string] =
  ## The `agentHarbor:` block of the user's own CodeTracer configuration
  ## (`findUserConfig`), read without writing anything; empty when there is
  ## none or it cannot be read. A `.config.yaml` in or above the working
  ## folder is never read (SEC-895), so it cannot name the server the API key
  ## is sent to.
  let file = findUserConfig()
  if file.len == 0: return
  # It holds the API key: a file other users can read is made 0600.
  discard tightenConfigFileMode(file)
  try:
    let config = parseConfig(readFile(file))
    if not config.isNil:
      result = (config.agentHarbor.baseUrl, config.agentHarbor.apiKey)
  except CatchableError:
    discard

proc chooseConfiguredServer*(env: EnvLookup = processEnv()): AgentHarborServerChoice =
  ## `chooseServer` over the user's own configuration.
  let configured = configuredAgentHarbor()
  chooseServer(configured.baseUrl, configured.apiKey, env)

proc newAgentHarborSource*(choice: AgentHarborServerChoice): AgentHarborSource =
  ## A live source over the chosen server and the opened-only strip it feeds,
  ## loading now. Nil when no server was found.
  if not choice.found: return nil
  let auth = if choice.apiKey.len > 0: apiKeyAuth(choice.apiKey)
             else: HarborAuth(kind: akNone)
  let source = AgentHarborSource(choice: choice,
    live: newLiveDataSource(choice.baseUrl, auth))
  let live = source.live
  source.timelines = newOpenedTimelines(live,
    proc(sessionId: string) = live.unfollowSession(sessionId))
  source.changes = newOpenedChanges(live)
  # Not standard error, where the terminal app draws its screen: the
  # front-end says it on its status line.
  live.logFailedReads(proc(line: string) = source.changesFailure = line)
  createRoot proc(disposeRoot: proc()) =
    source.disposeRoot = disposeRoot
    source.strip = newSessionTabStripVM(source.live, tabs = tsOpenedOnly)
    source.strip.load()
    source.inbox = newInboxVM(source.live, cursorName = "default")
    source.inbox.load()
  source

proc isClosed*(source: AgentHarborSource): bool =
  ## Nil, or closed: nothing is read or delivered any more.
  source.isNil or source.closed

proc tick*(source: AgentHarborSource): bool =
  ## Keeps the opened tabs' timelines in step with the strip, and delivers
  ## what the live source read since the last tick; true when either changed
  ## anything (the front-end redraws).
  if source.isNil or source.closed: return false
  result = source.timelines.sync(source.strip)
  if source.live.pump() > 0: result = true
  if source.timelines.sync(source.strip): result = true
  source.changes.sync(source.strip)

proc timelineOf*(source: AgentHarborSource; id: string): SessionTimelineVM =
  ## The activity of opened session `id`, nil when it has no tab (or the
  ## source is closed). Made at the first `tick` after its tab opened.
  if source.isNil or source.closed: return nil
  source.timelines.timelineOf(id)

proc partOf*(source: AgentHarborSource; id: string): SessionPart =
  ## The part opened session `id`'s tab shows, its activity at first.
  if source.isClosed: spActivity else: source.changes.partOf(id)

proc changesOf*(source: AgentHarborSource; id: string): ChangesVM =
  ## Opened session `id`'s changes, nil until its tab first showed them.
  if source.isClosed: nil else: source.changes.changesOf(id)

proc showPart*(source: AgentHarborSource; id: string; part: SessionPart): bool =
  ## Opened session `id`'s tab shows `part`; true when that changed it, false
  ## for a session with no tab. The changes load at their first showing.
  if source.isClosed: return false
  for tab in source.strip.tabs:
    if tab.id == id: return source.changes.show(id, part)

proc changesSession*(source: AgentHarborSource; id: string): tuple[title: string; ended: bool] =
  ## What opened session `id`'s Changes panel is told of its session.
  if source.isClosed: return
  for tab in source.strip.tabs:
    if tab.id == id: return (tab.title, tab.attention in {saEnded, saFailed})

proc takeChangesRequest*(source: AgentHarborSource; id: string): string =
  ## Why what opened session `id`'s Changes panel last asked of its host was
  ## not done, once; "" when it asked for nothing.
  if source.isClosed: "" else: source.changes.takeRequest(id)

proc takeChangesFailure*(source: AgentHarborSource): string =
  ## Why the last read of a session's changes failed, once, on one line; ""
  ## for none, and while no opened session has a Changes panel. The line names
  ## no session: a read of a tab closed since is said while another has one.
  if source.isNil or source.changesFailure.len == 0: return ""
  let why = source.changesFailure
  source.changesFailure = ""
  if source.closed or not source.changes.anyOpen: return ""
  for ch in why:
    result.add (if ch in {'\0' .. '\x1f', '\x7f'}: ' ' else: ch)

proc canStepInbox*(source: AgentHarborSource; next: bool): bool =
  ## Next (or Previous) can step: the inbox holds an item. Previous with
  ## nothing visited wraps to the last item.
  if source.isClosed: return false
  if next: source.inbox.canNext else: source.inbox.canPrev

proc stepInbox*(source: AgentHarborSource; next: bool): string =
  ## Next or Previous on the inbox, switching at once (the server is told
  ## behind it); "" when it stepped, else why not.
  if source.isClosed: return "the Agent Harbor source is closed"
  if not source.canStepInbox(next): return "nothing waits in the Agent Harbor inbox"
  discard (if next: source.inbox.next() else: source.inbox.prev())
  ""

proc takeInboxRequest*(source: AgentHarborSource): string =
  ## The session whose tab the inbox asked for since the last call, "" for
  ## none: a step taken here, or one taken on another front-end on the same
  ## cursor and followed here.
  if source.isClosed: return ""
  let requests = source.inbox.requests.val
  if requests == source.inboxRequests: return ""
  source.inboxRequests = requests
  source.inbox.requestedSession.val

proc listedCount*(source: AgentHarborSource): int =
  ## The sessions waiting in the session list (listed, no tab).
  if source.isNil or source.closed: 0 else: source.strip.listedSessions.len

proc unavailable*(source: AgentHarborSource): bool =
  ## The server refused the listing or could not be read.
  not source.isNil and not source.closed and source.strip.state.val == asError

proc sessionsMenu*(source: AgentHarborSource): ContextMenuModel =
  ## The session list the item opens (`agent_harbor_strip_views`); empty
  ## once the source is closed.
  if source.isNil or source.closed:
    return ContextMenuModel(kind: cmkAgentHarborSessions)
  sessionsMenuOf(source.strip)

proc tabInfos*(source: AgentHarborSource): seq[AgentTabInfo] =
  ## The opened sessions' tabs, as the front-end's tab list keeps them.
  if source.isNil or source.closed: return
  for tab in source.strip.tabs:
    result.add AgentTabInfo(id: tab.id, title: tab.title, tooltip: tab.tooltip)

proc viewOf*(source: AgentHarborSource; id: string): AgentSessionView =
  ## What session `id`'s tab shows (`agent_harbor_strip_views`), with the
  ## server this host follows.
  if source.isNil or source.closed:
    return AgentSessionView(shown: true, title: id)
  sessionViewOf(source.strip, id, serverNote = agentHarborServerNote(
    agentHarborServerLabel(source.choice.baseUrl, $source.choice.origin)),
    activityShown = true)   # the native hosts draw the activity below it

proc close*(source: AgentHarborSource) =
  ## Stops the live source and disposes the strip.
  if source.isNil or source.closed: return
  source.timelines.clear()
  source.changes.clear()
  source.closed = true
  source.inbox.dispose()
  source.strip.dispose()
  source.disposeRoot()
  source.live.close()
