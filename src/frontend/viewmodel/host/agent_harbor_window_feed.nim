## viewmodel/host/agent_harbor_window_feed.nim — a desktop window's Agent
## Harbor feed, served by the main process (manager decision D92).
##
## The main process follows the Agent Harbor server once for every window
## (`index/agent_harbor_follower.nim`). A window's feed subscribes over IPC
## (`CODETRACER::agent-harbor-subscribe`); when the main process answers
## which server it follows (`CODETRACER::agent-harbor-server`), the feed makes
## the window's data source, a `HostFedDataSource` that asks for listings over
## IPC (`CODETRACER::agent-harbor-load`) and follows an opened tab's session
## over IPC (`CODETRACER::agent-harbor-session-follow` and `-unfollow`),
## sends the operator's actions over IPC (`CODETRACER::agent-harbor-action`,
## CTF-M13: each request built here with no key), and
## hands it to the caller, which puts the session strip, and each opened
## tab's activity, over it. Every message the main process forwards
## (`CODETRACER::agent-harbor-message`) is delivered to that source. The
## window never connects to the server and never holds its key.
##
## The source's inbox (CTF-M7) is served the same way: it asks the main
## process to follow the inbox stream (`CODETRACER::agent-harbor-inbox-follow`),
## reads the inbox with a cursor (`-inbox-read`) and sends presses
## (`-inbox-post`) under its own ids; the answers and the stream's frames
## arrive with every other message. Every window's presses walk the user's
## one cursor, so a step taken in another window reaches this one as the
## stream's notice.
##
## With no server, the feed says why (`reason`) and makes no source. `close`
## unsubscribes; the main process stops its follower with the last window.
##
## The feed takes its host as an interface: the window's IPC to its main
## process, `window_ipc.RendererIpc` (Electron's `ipcRenderer` in the app; a
## loopback to the main process's modules in
## `src/frontend/tests/agent_harbor_window_feed_test.nim`). It imports nothing
## of Electron, so a page with no main process can load it: the desktop
## renderer's `ui.js`, which `ct host` serves to a browser. It is started only
## where there is a main process (`ui/agent_harbor_sessions`). JavaScript only.

when not defined(js):
  {.error: "agent_harbor_window_feed is the desktop renderer's (JS).".}

import std/jsffi

import nim_agents/agent_harbor/inbox_cursor
import nim_agents_isonim_viewmodels/agent_harbor/[data_source, host_fed_source]
import ../../headless_app/agent_harbor_words
import ./window_ipc
import ./main_process_wire

export agent_harbor_words

type
  AgentHarborWindowFeed* = ref object
    ipc: RendererIpc
    source: HostFedDataSource
    found*: bool        ## the main process follows a server
    label*: string      ## "live: <server>", when found
    reason*: string     ## why there is no server, when not found
    started, closed: bool

const NoMainProcessReason =
  "this window has no main process to follow an Agent Harbor server"
  ## `reason` for a feed made with no IPC (`newAgentHarborWindowFeed(nil)`).

proc newAgentHarborWindowFeed*(ipc: RendererIpc): AgentHarborWindowFeed =
  ## A window's feed over `ipc`, its IPC to the main process. Nil `ipc` makes
  ## a feed that starts nothing and says why (`NoMainProcessReason`): there is
  ## no main process to ask.
  AgentHarborWindowFeed(ipc: ipc)

proc source*(feed: AgentHarborWindowFeed): AgentHarborDataSource =
  ## The window's source, nil until the main process named a server.
  AgentHarborDataSource(feed.source)

proc isUndefinedOrNull(value: JsObject): bool {.importjs: "((#) == null)".}

proc inboxRequests(ipc: RendererIpc): InboxRequests =
  ## The source's inbox, asked of the main process over IPC.
  proc read(loadId: int; cursorName: string) =
    ipc.send(cstring(AgentHarborInboxReadChannel),
             JsObject{loadId: loadId, cursorName: cstring(cursorName)})
  proc post(postId: int; cursorName: string; post: CursorPost) =
    ipc.send(cstring(AgentHarborInboxPostChannel), JsObject{
      postId: postId, cursorName: cstring(cursorName),
      direction: cstring($post.direction),
      expectedVersion: post.expectedVersion.float,
      landedOn: cstring(post.landedOn)})
  proc follow() =
    ipc.send(cstring(AgentHarborInboxFollowChannel), JsObject{})
  InboxRequests(read: read, post: post, follow: follow)

proc start*(feed: AgentHarborWindowFeed;
            onSource: proc(source: AgentHarborDataSource)) =
  ## Subscribes. `onSource` is called once, with the window's source, when
  ## the main process names the server it follows; never when there is none.
  ## A feed with no IPC subscribes to nothing and says why.
  if feed.started or feed.closed: return
  if feed.ipc.isNil:
    feed.found = false
    feed.reason = NoMainProcessReason
    return
  feed.started = true
  let target = feed
  feed.ipc.listen(cstring(AgentHarborServerChannel), proc(payload: JsObject) =
    if target.closed: return
    target.found = not payload[cstring"found"].isUndefinedOrNull and
                   payload[cstring"found"].to(bool)
    target.label = if payload[cstring"label"].isUndefinedOrNull: ""
                   else: $payload[cstring"label"].to(cstring)
    target.reason = if payload[cstring"reason"].isUndefinedOrNull: ""
                    else: $payload[cstring"reason"].to(cstring)
    if target.found and target.source.isNil:
      let ipc = target.ipc
      proc follow(sessionId: string; follow, alreadyRead: int) =
        ipc.send(cstring(AgentHarborFollowChannel), JsObject{
          sessionId: cstring(sessionId), follow: follow,
          alreadyRead: alreadyRead})
      proc unfollow(sessionId: string; follow: int) =
        ipc.send(cstring(AgentHarborUnfollowChannel), JsObject{
          sessionId: cstring(sessionId), follow: follow})
      target.source = newHostFedDataSource(
        proc(loadId, pageSize: int) =
          ipc.send(cstring(AgentHarborLoadChannel),
                   JsObject{loadId: loadId, pageSize: pageSize}),
        label = target.label,
        sessions = SessionRequests(follow: follow, unfollow: unfollow),
        inbox = inboxRequests(ipc),
        actions = proc(request: HostActionRequest) =
          ipc.send(cstring(AgentHarborActionChannel),
                   JsObject{text: cstring(encodeActionRequest(request))}))
      onSource(target.source))
  feed.ipc.listen(cstring(AgentHarborMessageChannel), proc(payload: JsObject) =
    if target.closed or target.source.isNil: return
    var message: HostMessage
    try:
      message = decodeHostMessage($payload[cstring"text"].to(cstring))
    except ValueError:
      return   # not a message this window can read; the main process wrote it
    discard target.source.deliver(message))
  feed.ipc.send(cstring(AgentHarborSubscribeChannel), JsObject{})

proc unfollowSession*(feed: AgentHarborWindowFeed; sessionId: string) =
  ## Stops following session `sessionId` (its tab closed); nothing more of
  ## it is delivered.
  if not feed.source.isNil: feed.source.unfollowSession(sessionId)

proc errorWords*(feed: AgentHarborWindowFeed; error: string): string =
  ## The session list's words for the strip's `error`.
  agentHarborErrorWords(error)

proc close*(feed: AgentHarborWindowFeed) =
  ## Unsubscribes; nothing more is delivered to the source.
  if feed.closed: return
  feed.closed = true
  if feed.started:
    feed.ipc.send(cstring(AgentHarborUnsubscribeChannel), JsObject{})
  if not feed.source.isNil:
    feed.source.close()
