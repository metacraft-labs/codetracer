## headless_app/agent_harbor_timelines.nim -- one activity timeline per
## opened Agent Harbor session's tab, for every front-end that shows them.
##
## Each opened session's tab shows the session's activity, live: one
## `SessionTimelineVM` per opened tab, made and loaded when the tab opens
## and disposed when it closes, at which the source stops following the
## session (`unfollow`, the source's own: the native `LiveDataSource`'s, or
## a desktop window's `HostFedDataSource`'s). `sync` keeps the timelines in
## step with the strip's tabs, so a tab opened from the session list, closed
## by the operator or dropped by the server is handled the same way in every
## host. The native hosts call it on every tick (`agent_harbor_host`); the
## desktop window whenever its strip changes (`ui/agent_harbor_sessions`).
##
## Pure: native and JavaScript.

import std/tables

import isonim/core/owner
import nim_agents_isonim_viewmodels
import nim_agents_isonim_viewmodels/agent_harbor/session_timeline_vm

export session_timeline_vm

type
  OpenedTimeline = object
    ## An opened session's activity: its timeline and the reactive root it
    ## lives in.
    vm: SessionTimelineVM
    disposeRoot: proc()

  OpenedTimelines* = ref object
    source: AgentHarborDataSource
    unfollow: proc(sessionId: string)
      ## Stops the source following a session whose tab closed.
    timelines: Table[string, OpenedTimeline]
      ## One per opened session's tab, by session id.

proc newOpenedTimelines*(source: AgentHarborDataSource;
                         unfollow: proc(sessionId: string)): OpenedTimelines =
  ## The timelines of the tabs opened over `source`; `unfollow` stops the
  ## source following a session when its tab closes.
  OpenedTimelines(source: source, unfollow: unfollow)

proc drop(timelines: OpenedTimelines; id: string) =
  ## Disposes session `id`'s timeline and stops following the session.
  var opened: OpenedTimeline
  if not timelines.timelines.pop(id, opened): return
  opened.vm.dispose()
  opened.disposeRoot()
  if not timelines.unfollow.isNil: timelines.unfollow(id)

proc sync*(timelines: OpenedTimelines; strip: SessionTabStripVM): bool =
  ## Keeps one timeline per tab of `strip`: a new tab's is made and loads, a
  ## closed tab's is dropped. True when it changed anything.
  if timelines.isNil or strip.isNil: return false
  var opened: seq[string]
  for tab in strip.tabs: opened.add tab.id
  var gone: seq[string]
  for id in timelines.timelines.keys:
    if id notin opened: gone.add id
  for id in gone:
    timelines.drop(id)
    result = true
  for id in opened:
    if timelines.timelines.hasKey(id): continue
    var entry = OpenedTimeline()
    let source = timelines.source
    let sessionId = id   # a copy: the loop's `id` is borrowed
    # Detached: a timeline lives until its tab closes, which `drop` decides,
    # even when `sync` runs inside a computation (the desktop window calls
    # it from the strip's effect, which re-runs on every change).
    createDetachedRoot proc(disposeRoot: proc()) =
      entry.disposeRoot = disposeRoot
      entry.vm = newSessionTimelineVM(source, sessionId)
      entry.vm.load()
    timelines.timelines[sessionId] = entry
    result = true

proc timelineOf*(timelines: OpenedTimelines; id: string): SessionTimelineVM =
  ## The activity of opened session `id`, nil when it has no tab. Made at the
  ## first `sync` after its tab opened.
  if timelines.isNil: return nil
  timelines.timelines.getOrDefault(id).vm

proc clear*(timelines: OpenedTimelines) =
  ## Drops every timeline (the host closes), unfollowing each session.
  if timelines.isNil: return
  var ids: seq[string]
  for id in timelines.timelines.keys: ids.add id
  for id in ids: timelines.drop(id)
