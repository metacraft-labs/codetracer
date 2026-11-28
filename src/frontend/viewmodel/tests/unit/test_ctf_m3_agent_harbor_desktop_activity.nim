## test_ctf_m3_agent_harbor_desktop_activity.nim -- CTF-M3, the desktop
## app: an opened Agent Harbor session's tab shows the session's activity,
## fed through the window's IPC-fed source (manager decision D92).
##
## The chain is the desktop app's, without Electron: the main process's hub
## (`viewmodel/host/agent_harbor_hub`) routes what the follower posts; the
## window's `HostFedDataSource` asks for the fleet and for each opened
## session's follow through the hub, as its IPC requests do
## (`agent_harbor_window_feed`), and is delivered the hub's messages as the
## IPC text a window decodes; the window keeps one timeline per opened tab
## through the module the native hosts use (`headless_app/
## agent_harbor_timelines`); and the tab's activity is the Agent Activity
## view (`renderAgentHarborSessionActivity`) on IsoNim's mock renderer, as
## the window mounts it (`ui/agent_harbor_sessions`).
##
## What is pinned: opening a tab asks the main process to follow the
## session, for that window alone; the session's history, once delivered,
## is drawn as the timeline's lines, with their facts; a later event is
## drawn as a new line; another window's follow of the same session never
## reaches this one; closing the tab stops the follow in the main process.
##
## One stand-in, justified: the follower's messages are written by this test
## in the shapes `node_follower` posts (`host_messages`), because the
## follower runs only on Node against a server. The follower itself is
## tested against a real server in nim-agents-isonim-viewmodels
## (`test_node_follower_sessions`), and the whole chain in the desktop app's
## Playwright spec (`session-chrome/agent-harbor-sessions.spec.ts`). Every
## session and event is invented.

import std/[json, sequtils, strutils, tables, unittest]

import isonim/core/owner
import isonim/testing/mock_dom
import nim_agents_isonim_viewmodels
import nim_agents_isonim_viewmodels/agent_harbor/host_fed_source

import ../../host/agent_harbor_hub
import ../../views/isonim_agent_harbor_session_activity_view
import ../../../headless_app/agent_harbor_timelines

const
  Session = "5e551011-0000-4000-8000-0000000000d1"
  Window = 7
  OtherWindow = 8

proc listing(): string =
  $(%*{"total": 1, "items": [{"id": Session,
    "task": {"prompt": "Add jitter to the upload client"},
    "agent": {"agent": {"software": "Claude", "version": "4.2.0"}},
    "status": "running", "createdAt": "2026-01-15T09:18:50.763Z",
    "updatedAt": "2026-01-15T09:20:00.000Z"}]})

proc event(n: int; body: JsonNode): string =
  var event = body.copy
  event["timestamp"] = %(1768468730000 + n * 1000)
  $event

proc history(): seq[string] =
  @[event(1, %*{"type": "status", "status": "running"}),
    event(2, %*{"type": "user_input", "content": "Add jitter to the upload client."}),
    event(3, %*{"type": "file_read", "path": "src/upload/client.py"})]

type Desktop = ref object
  ## The main process's hub and one window's source over it.
  hub: AgentHarborHub
  source: HostFedDataSource
  followerFollows: seq[tuple[session: string, follow: int]]
    ## What the follower was asked to follow (the hub's ids).
  followerUnfollows: seq[tuple[session: string, follow: int]]

proc deliverTo(desktop: Desktop; deliveries: seq[HubDelivery]; window = Window) =
  ## Each delivery for the window, as the IPC text it decodes.
  for delivery in deliveries:
    if delivery.window == window:
      discard desktop.source.deliver(decodeHostMessage(delivery.text))

proc post(desktop: Desktop; message: HostMessage) =
  ## The follower posts a message; the hub routes it.
  desktop.deliverTo(desktop.hub.route(message))

proc newDesktop(): Desktop =
  let desktop = Desktop(hub: newAgentHarborHub())
  discard desktop.hub.subscribe(Window)
  proc load(loadId, pageSize: int) =
    let id = desktop.hub.requestLoad(Window, loadId)
    desktop.post(HostMessage(kind: hmFleet, loadId: id, ok: true, text: listing()))
  proc follow(session: string; follow, alreadyRead: int) =
    let id = desktop.hub.requestFollow(Window, session, follow, alreadyRead)
    desktop.followerFollows.add (session, id)
  proc unfollow(session: string; follow: int) =
    let id = desktop.hub.requestUnfollow(Window, session, follow)
    if id >= 0: desktop.followerUnfollows.add (session, id)
  desktop.source = newHostFedDataSource(load, label = "live: test",
    sessions = SessionRequests(follow: follow, unfollow: unfollow))
  desktop

proc sessionMessage(kind: HostMessageKind; follow: int; text = "";
                    data = ""): HostMessage =
  HostMessage(kind: kind, stream: hsSession, session: Session, follow: follow,
              ok: kind == hmSessionCount, text: text, event: "session", data: data)

proc attr(n: MockNode; name: string): string =
  n.attributes.getOrDefault("data-ah-" & name, "")

proc collect(n: MockNode; name: string; into: var seq[MockNode]) =
  if n.attributes.hasKey("data-ah-" & name): into.add n
  for child in n.children: collect(child, name, into)

proc lines(panel: MockNode): seq[MockNode] = collect(panel, "line", result)

proc render(vm: SessionTimelineVM): MockNode =
  renderAgentHarborSessionActivity[MockRenderer, MockNode](MockRenderer(), vm)

suite "CTF-M3: the desktop tab's activity, through the window's IPC-fed source":
  test "an opened tab follows its session for that window and draws its history":
    let desktop = newDesktop()
    var asked: seq[(string, int)]
    var state = ""
    var drawn, expected: seq[string]
    var texts, expectedTexts: seq[string]
    createRoot proc(disposeRoot: proc()) =
      let strip = newSessionTabStripVM(desktop.source, tabs = tsOpenedOnly)
      let timelines = newOpenedTimelines(desktop.source,
        proc(id: string) = desktop.source.unfollowSession(id))
      strip.load()
      discard strip.openSession(Session)
      discard timelines.sync(strip)
      asked = desktop.followerFollows
      let follow = if asked.len > 0: asked[0][1] else: -1
      desktop.post(sessionMessage(hmSessionCount, follow, text = $history().len))
      for data in history():
        desktop.post(sessionMessage(hmFrame, follow, data = data))
      let vm = timelines.timelineOf(Session)
      let panel = vm.render
      state = panel.attr("state")
      drawn = panel.lines.mapIt(it.attr("line"))
      expected = vm.lines.mapIt(it.id)
      texts = panel.lines.mapIt(it.attr("text"))
      expectedTexts = vm.lines.mapIt(it.text)
      timelines.clear()
      strip.dispose()
      disposeRoot()
    check asked.len == 1
    check asked.len == 1 and asked[0][0] == Session
    check state == "ready"
    check drawn.len > 0
    check drawn == expected
    check texts == expectedTexts
    check texts.anyIt("upload" in it.toLowerAscii)

  test "an event after the history is drawn as a new line":
    let desktop = newDesktop()
    var before, after: int
    var last = ""
    createRoot proc(disposeRoot: proc()) =
      let strip = newSessionTabStripVM(desktop.source, tabs = tsOpenedOnly)
      let timelines = newOpenedTimelines(desktop.source,
        proc(id: string) = desktop.source.unfollowSession(id))
      strip.load()
      discard strip.openSession(Session)
      discard timelines.sync(strip)
      let follow = desktop.followerFollows[0].follow
      desktop.post(sessionMessage(hmSessionCount, follow, text = $history().len))
      for data in history():
        desktop.post(sessionMessage(hmFrame, follow, data = data))
      let vm = timelines.timelineOf(Session)
      let panel = vm.render
      before = panel.lines.len
      desktop.post(sessionMessage(hmFrame, follow, data = event(4,
        %*{"type": "user_input", "content": "Then run the retry tests."})))
      after = panel.lines.len
      last = panel.lines[^1].attr("text")
      timelines.clear()
      strip.dispose()
      disposeRoot()
    check after == before + 1
    check "retry tests" in last

  test "another window's follow of the same session never reaches this one":
    let desktop = newDesktop()
    discard desktop.hub.subscribe(OtherWindow)
    var lineCount = -1
    var state = ""
    createRoot proc(disposeRoot: proc()) =
      let strip = newSessionTabStripVM(desktop.source, tabs = tsOpenedOnly)
      let timelines = newOpenedTimelines(desktop.source,
        proc(id: string) = desktop.source.unfollowSession(id))
      strip.load()
      discard strip.openSession(Session)
      discard timelines.sync(strip)
      # The other window follows the session too, under the same window-side
      # id; its history is posted, and only this window's count.
      let other = desktop.hub.requestFollow(OtherWindow, Session, follow = 1)
      let mine = desktop.followerFollows[0].follow
      desktop.post(sessionMessage(hmSessionCount, other, text = "1"))
      desktop.post(sessionMessage(hmFrame, other, data = history()[0]))
      desktop.post(sessionMessage(hmSessionCount, mine, text = "2"))
      let vm = timelines.timelineOf(Session)
      state = vm.render.attr("state")
      desktop.post(sessionMessage(hmFrame, mine, data = history()[1]))
      desktop.post(sessionMessage(hmFrame, mine, data = history()[2]))
      lineCount = vm.render.lines.len
      timelines.clear()
      strip.dispose()
      disposeRoot()
    # Still loading after the other window's whole history: it never came.
    check state == "loading"
    check lineCount > 0

  test "closing the tab stops the follow in the main process":
    let desktop = newDesktop()
    var followingOpen, followingClosed: bool
    var timelineGone = false
    createRoot proc(disposeRoot: proc()) =
      let strip = newSessionTabStripVM(desktop.source, tabs = tsOpenedOnly)
      let timelines = newOpenedTimelines(desktop.source,
        proc(id: string) = desktop.source.unfollowSession(id))
      strip.load()
      discard strip.openSession(Session)
      discard timelines.sync(strip)
      followingOpen = desktop.source.following(Session)
      discard strip.close(Session)
      discard timelines.sync(strip)
      followingClosed = desktop.source.following(Session)
      timelineGone = timelines.timelineOf(Session).isNil
      strip.dispose()
      disposeRoot()
    check followingOpen
    check not followingClosed
    check timelineGone
    check desktop.followerUnfollows.len == 1
    check desktop.followerUnfollows.len == 1 and
      desktop.followerUnfollows[0] == desktop.followerFollows[0]
