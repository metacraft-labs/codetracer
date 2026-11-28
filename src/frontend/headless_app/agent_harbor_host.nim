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
## The server is, in order: `CODETRACER_AGENT_HARBOR_URL`, the configuration's
## `agentHarbor.baseUrl`, and the local Agent Harbor daemon's published
## endpoint. The first two are the server CodeTracer also starts agent
## sessions on, with their API key; the local daemon is called without one.
## With none of them a front-end has no Agent Harbor source and draws nothing
## of it.
##
## Each opened session's tab shows the session's activity, live: the host
## keeps one `SessionTimelineVM` per opened tab (`timelineOf`), made and
## loaded when the tab opens and disposed when it closes, at which the live
## source stops following the session (`unfollowSession`). The timelines are
## kept in step with the strip's tabs on every `tick`, so a tab opened from
## the session list, closed by the operator or dropped by the server is
## handled the same way.
##
## The live source's workers do the network; the front-end's loop calls
## `tick`, which delivers what they read on the loop's own thread and never
## blocks. Native only: the live source is.

import std/[os, strutils, tables]

import isonim/core/[owner, signals]
import nim_agent_harbor
import ./[agent_harbor_strip_views, agent_harbor_words, agent_session_model,
         pane_clicks, welcome_tabs]
import ../../common/config
import nim_agents_isonim_viewmodels
import nim_agents_isonim_viewmodels/agent_harbor/live_source
import nim_agents_isonim_viewmodels/agent_harbor/session_timeline_vm

export live_source, session_timeline_vm, agent_session_model,
       agent_harbor_strip_views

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

  OpenedTimeline = object
    ## An opened session's activity: its timeline and the reactive root it
    ## lives in.
    vm: SessionTimelineVM
    disposeRoot: proc()

  AgentHarborSource* = ref object
    choice*: AgentHarborServerChoice
    live*: LiveDataSource
    strip*: SessionTabStripVM
    timelines: Table[string, OpenedTimeline]
      ## One per opened session's tab, by session id.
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

proc configuredAgentHarbor*(folder: string): tuple[baseUrl, apiKey: string] =
  ## The `agentHarbor:` block of the CodeTracer configuration that applies to
  ## `folder` (its nearest `.config.yaml`, else the user's), read without
  ## writing anything; empty when there is none or it cannot be read.
  var file = findConfig(folder, configPath)
  if file.len == 0:
    file = userConfigDir / configPath
  if not fileExists(file): return
  try:
    let config = parseConfig(readFile(file))
    if not config.isNil:
      result = (config.agentHarbor.baseUrl, config.agentHarbor.apiKey)
  except CatchableError:
    discard

proc chooseConfiguredServer*(folder: string;
                             env: EnvLookup = processEnv()): AgentHarborServerChoice =
  ## `chooseServer` over the configuration that applies to `folder`.
  let configured = configuredAgentHarbor(folder)
  chooseServer(configured.baseUrl, configured.apiKey, env)

proc newAgentHarborSource*(choice: AgentHarborServerChoice): AgentHarborSource =
  ## A live source over the chosen server and the opened-only strip it feeds,
  ## loading now. Nil when no server was found.
  if not choice.found: return nil
  let auth = if choice.apiKey.len > 0: apiKeyAuth(choice.apiKey)
             else: HarborAuth(kind: akNone)
  let source = AgentHarborSource(choice: choice,
    live: newLiveDataSource(choice.baseUrl, auth))
  createRoot proc(disposeRoot: proc()) =
    source.disposeRoot = disposeRoot
    source.strip = newSessionTabStripVM(source.live, tabs = tsOpenedOnly)
    source.strip.load()
  source

proc isClosed*(source: AgentHarborSource): bool =
  ## Nil, or closed: nothing is read or delivered any more.
  source.isNil or source.closed

proc dropTimeline(source: AgentHarborSource; id: string) =
  ## Disposes session `id`'s timeline and stops following the session.
  var opened: OpenedTimeline
  if not source.timelines.pop(id, opened): return
  opened.vm.dispose()
  opened.disposeRoot()
  source.live.unfollowSession(id)

proc syncTimelines(source: AgentHarborSource): bool =
  ## Keeps one timeline per opened tab: a new tab's is made and loads, a
  ## closed tab's is dropped. True when it changed anything.
  var opened: seq[string]
  for tab in source.strip.tabs: opened.add tab.id
  var gone: seq[string]
  for id in source.timelines.keys:
    if id notin opened: gone.add id
  for id in gone:
    source.dropTimeline(id)
    result = true
  for id in opened:
    if source.timelines.hasKey(id): continue
    var entry = OpenedTimeline()
    let live = source.live
    let sessionId = id   # a copy: the loop's `id` is borrowed
    createRoot proc(disposeRoot: proc()) =
      entry.disposeRoot = disposeRoot
      entry.vm = newSessionTimelineVM(live, sessionId)
      entry.vm.load()
    source.timelines[sessionId] = entry
    result = true

proc tick*(source: AgentHarborSource): bool =
  ## Keeps the opened tabs' timelines in step with the strip, and delivers
  ## what the live source read since the last tick; true when either changed
  ## anything (the front-end redraws).
  if source.isNil or source.closed: return false
  result = source.syncTimelines()
  if source.live.pump() > 0: result = true
  if source.syncTimelines(): result = true

proc timelineOf*(source: AgentHarborSource; id: string): SessionTimelineVM =
  ## The activity of opened session `id`, nil when it has no tab (or the
  ## source is closed). Made at the first `tick` after its tab opened.
  if source.isNil or source.closed: return nil
  source.timelines.getOrDefault(id).vm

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
  var ids: seq[string]
  for id in source.timelines.keys: ids.add id
  for id in ids: source.dropTimeline(id)
  source.closed = true
  source.strip.dispose()
  source.disposeRoot()
  source.live.close()
