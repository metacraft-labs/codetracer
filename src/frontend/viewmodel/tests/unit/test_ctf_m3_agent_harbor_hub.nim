## test_ctf_m3_agent_harbor_hub.nim — CTF-M3, the desktop app's session
## list (manager decision D92): the main process follows the Agent Harbor
## server once for the whole app, and the hub decides which window receives
## each message it reads.
##
## The rules pinned here:
##   * a window receives the feed only after it subscribes, and stops
##     receiving it when it unsubscribes (or closes);
##   * every subscribed window receives every stream message (the frames
##     and the connection's state);
##   * a listing answers only the window that asked, under the load id that
##     window used, even when two windows used the same id;
##   * a window that subscribes late is told the connection's current state
##     at once, so its source does not wait for the next change to learn it;
##   * a window that subscribes again is a reloaded page: it starts afresh,
##     told the state again, and nothing its old page asked for reaches it;
##   * the follower is needed while one window is subscribed, and not after
##     the last one leaves.
##
## No mocks: the hub is pure, and the messages are the real
## `host_messages` values, compared as the IPC text a window decodes.

import std/[sequtils, unittest]
import nim_agents_isonim_viewmodels/agent_harbor/host_messages
import ../../host/agent_harbor_hub

proc frame(cursor: string): HostMessage =
  HostMessage(kind: hmFrame, stream: hsLifecycle, event: "lifecycle",
    id: cursor, data: """{"kind":"session_created","sessionId":"s-""" &
      cursor & """","status":"queued"}""")

proc windowsOf(deliveries: seq[HubDelivery]): seq[int] =
  deliveries.mapIt(it.window)

proc messagesOf(deliveries: seq[HubDelivery]): seq[HostMessage] =
  deliveries.mapIt(decodeHostMessage(it.text))

suite "CTF-M3: the main process's Agent Harbor hub (D92)":

  test "no window has subscribed: nothing is delivered and no follower is needed":
    let hub = newAgentHarborHub()
    check not hub.needsFollower
    check hub.route(frame("e-1")).len == 0

  test "every subscribed window receives every frame, in order of subscribing":
    let hub = newAgentHarborHub()
    discard hub.subscribe(3)
    discard hub.subscribe(1)
    check hub.needsFollower
    let got = hub.route(frame("e-1"))
    check got.windowsOf == @[3, 1]
    check got.messagesOf == @[frame("e-1"), frame("e-1")]

  test "a window that subscribes again (its page reloaded) starts afresh, once":
    # A page subscribes once per load, so a second subscription from the
    # same window is a reloaded page: it numbers its loads from 1 again, and
    # what the old page asked for must not reach it.
    let hub = newAgentHarborHub()
    discard hub.subscribe(2)
    let old = hub.requestLoad(2, loadId = 1)
    discard hub.subscribe(2)
    check hub.route(frame("e-1")).windowsOf == @[2]
    check hub.route(HostMessage(kind: hmFleet, loadId: old, ok: true,
                                text: "{}")).len == 0

  test "a listing answers only the window that asked, under its own load id":
    let hub = newAgentHarborHub()
    discard hub.subscribe(1)
    discard hub.subscribe(2)
    # Both windows number their loads from 1.
    let a = hub.requestLoad(1, loadId = 1)
    let b = hub.requestLoad(2, loadId = 1)
    check a > 0 and b > 0 and a != b
    let toB = hub.route(HostMessage(kind: hmFleet, loadId: b, ok: true,
                                    text: """{"items":[],"total":0}"""))
    check toB.windowsOf == @[2]
    check toB.messagesOf[0].loadId == 1
    check toB.messagesOf[0].ok
    let toA = hub.route(HostMessage(kind: hmFleet, loadId: a, ok: false,
                                    text: "Harbor session list failed (HTTP 401)"))
    check toA.windowsOf == @[1]
    check toA.messagesOf[0].loadId == 1
    check not toA.messagesOf[0].ok
    # Each listing is answered once.
    check hub.route(HostMessage(kind: hmFleet, loadId: a, ok: true,
                                text: "{}")).len == 0

  test "a window that has not subscribed cannot ask for a listing":
    let hub = newAgentHarborHub()
    check hub.requestLoad(5, loadId = 1) == -1

  test "a window that leaves receives nothing more, and its listings are dropped":
    let hub = newAgentHarborHub()
    discard hub.subscribe(1)
    discard hub.subscribe(2)
    let pending = hub.requestLoad(2, loadId = 4)
    hub.unsubscribe(2)
    check hub.route(frame("e-2")).windowsOf == @[1]
    check hub.route(HostMessage(kind: hmFleet, loadId: pending, ok: true,
                                text: "{}")).len == 0
    hub.unsubscribe(1)
    check not hub.needsFollower

  test "a window that leaves and comes back is not answered for what it asked before":
    # A reloaded window subscribes again and numbers its loads from 1 again,
    # so an answer to its old load would land on a load it never made.
    let hub = newAgentHarborHub()
    discard hub.subscribe(2)
    let old = hub.requestLoad(2, loadId = 1)
    hub.unsubscribe(2)
    discard hub.subscribe(2)
    let fresh = hub.requestLoad(2, loadId = 1)
    check hub.route(HostMessage(kind: hmFleet, loadId: old, ok: true,
                                text: "{}")).len == 0
    check hub.route(HostMessage(kind: hmFleet, loadId: fresh, ok: true,
                                text: "{}")).windowsOf == @[2]

  test "a window that subscribes late is told the connection's state at once":
    let hub = newAgentHarborHub()
    discard hub.subscribe(1)
    # Before any state, a new window is told nothing.
    check hub.subscribe(9).len == 0
    hub.unsubscribe(9)
    discard hub.route(HostMessage(kind: hmConnecting, stream: hsLifecycle))
    discard hub.route(HostMessage(kind: hmConnected, stream: hsLifecycle))
    discard hub.route(frame("e-1"))
    let told = hub.subscribe(2)
    check told.windowsOf == @[2]
    check told.messagesOf == @[HostMessage(kind: hmConnected, stream: hsLifecycle)]
    discard hub.route(HostMessage(kind: hmDisconnected, stream: hsLifecycle,
                                  text: "the feed stalled"))
    let later = hub.subscribe(4)
    check later.messagesOf == @[HostMessage(kind: hmDisconnected,
      stream: hsLifecycle, text: "the feed stalled")]
    # A reloaded page is told it again.
    check hub.subscribe(4).messagesOf == later.messagesOf

  test "the follower is started again for a window after the last one left":
    let hub = newAgentHarborHub()
    discard hub.subscribe(1)
    discard hub.route(HostMessage(kind: hmConnected, stream: hsLifecycle))
    hub.unsubscribe(1)
    check not hub.needsFollower
    # A new follower starts from nothing: the old connection's state is not
    # told to the next window.
    hub.followerStopped()
    check hub.subscribe(7).len == 0
    check hub.needsFollower

# ---------------------------------------------------------------------------
# One session's activity (an opened Agent Harbor tab)
# ---------------------------------------------------------------------------

proc sessionFrame(session: string; follow: int; data = "{}"): HostMessage =
  HostMessage(kind: hmFrame, stream: hsSession, session: session,
              follow: follow, event: "session", data: data)

suite "CTF-M3: the hub routes each window's session follows (D92)":
  # Each window numbers its own follows of sessions, as it numbers its loads;
  # a session's messages go to the window that follows it, under its own
  # follow id, and to no other.

  test "a session's messages reach only the window that follows it, under its own id":
    let hub = newAgentHarborHub()
    discard hub.subscribe(1)
    discard hub.subscribe(2)
    let first = hub.requestFollow(1, "s-a", follow = 1)
    let second = hub.requestFollow(2, "s-a", follow = 1)
    let toFirst = hub.route(sessionFrame("s-a", first, "{\"n\":1}"))
    let toSecond = hub.route(sessionFrame("s-a", second, "{\"n\":2}"))
    check first > 0
    check second > 0
    check first != second
    check toFirst.windowsOf == @[1]
    check toFirst.messagesOf == @[sessionFrame("s-a", 1, "{\"n\":1}")]
    check toSecond.windowsOf == @[2]
    check toSecond.messagesOf == @[sessionFrame("s-a", 1, "{\"n\":2}")]

  test "a session's connection state is not the feed's, and is told to no one else":
    let hub = newAgentHarborHub()
    discard hub.subscribe(1)
    let follow = hub.requestFollow(1, "s-a", follow = 4)
    let got = hub.route(HostMessage(kind: hmConnecting, stream: hsSession,
                                    session: "s-a", follow: follow))
    let late = hub.subscribe(2)
    check got.windowsOf == @[1]
    check got.messagesOf[0].follow == 4
    check late.len == 0

  test "a follow the hub did not give is delivered to no one":
    let hub = newAgentHarborHub()
    discard hub.subscribe(1)
    discard hub.requestFollow(1, "s-a", follow = 1)
    check hub.route(sessionFrame("s-a", 999)).len == 0
    check hub.route(HostMessage(kind: hmSessionCount, stream: hsSession,
      session: "s-b", follow: 1, ok: true, text: "3")).len == 0

  test "a window that has not subscribed cannot follow a session":
    let hub = newAgentHarborHub()
    check hub.requestFollow(5, "s-a", follow = 1) < 0

  test "unfollowing gives the follower's id once, and nothing more is delivered":
    let hub = newAgentHarborHub()
    discard hub.subscribe(1)
    let follow = hub.requestFollow(1, "s-a", follow = 2)
    let stopped = hub.requestUnfollow(1, "s-a", follow = 2)
    let again = hub.requestUnfollow(1, "s-a", follow = 2)
    check stopped == follow
    check again < 0
    check hub.route(sessionFrame("s-a", follow)).len == 0

  test "a session followed again by the same window is a new follow of the follower":
    let hub = newAgentHarborHub()
    discard hub.subscribe(1)
    let resumed = hub.requestFollow(1, "s-a", follow = 3)
    # Read once in a final state that left it: the window asks again under
    # the same follow, and the old one is stopped first.
    let renewed = hub.requestFollow(1, "s-a", follow = 3, alreadyRead = 5)
    check renewed != resumed
    check hub.takeStoppedFollows() == @[("s-a", resumed)]
    check hub.route(sessionFrame("s-a", resumed)).len == 0
    check hub.route(sessionFrame("s-a", renewed)).windowsOf == @[1]

  test "a window that leaves, or reloads, has its follows stopped":
    let hub = newAgentHarborHub()
    discard hub.subscribe(1)
    discard hub.subscribe(2)
    let a = hub.requestFollow(1, "s-a", follow = 1)
    let b = hub.requestFollow(2, "s-b", follow = 1)
    hub.unsubscribe(1)
    let afterLeave = hub.takeStoppedFollows()
    discard hub.subscribe(2)   # its page reloaded
    let afterReload = hub.takeStoppedFollows()
    check afterLeave == @[("s-a", a)]
    check afterReload == @[("s-b", b)]
    check hub.takeStoppedFollows().len == 0
    check hub.route(sessionFrame("s-b", b)).len == 0

  test "a stopped follower's follows are forgotten":
    let hub = newAgentHarborHub()
    discard hub.subscribe(1)
    let follow = hub.requestFollow(1, "s-a", follow = 1)
    hub.followerStopped()
    check hub.route(sessionFrame("s-a", follow)).len == 0
    check hub.takeStoppedFollows().len == 0

proc actionAnswer(id: int; ok = true; text = "accepted by Agent Harbor";
                  missing = false): HostMessage =
  HostMessage(kind: hmActionAnswer, loadId: id, ok: ok, text: text,
              missing: missing)

suite "CTF-M13: the operator's actions through the hub (D92)":
  # An action's answer reaches only the window that sent the action, under
  # the id that window used, as a listing's does.

  test "an action's answer reaches only the window that sent it, under its own id":
    let hub = newAgentHarborHub()
    discard hub.subscribe(1)
    discard hub.subscribe(2)
    let first = hub.requestAction(1, actionId = 1)
    let second = hub.requestAction(2, actionId = 1)   # the same window id
    check first > 0 and second > 0 and first != second
    let got = hub.route(actionAnswer(second, ok = false, text = "refused",
                                     missing = true))
    check got.windowsOf == @[2]
    check got.messagesOf == @[actionAnswer(1, ok = false, text = "refused",
                                           missing = true)]
    check hub.route(actionAnswer(first)).messagesOf == @[actionAnswer(1)]

  test "an action is answered once; an id the hub did not give reaches no one":
    let hub = newAgentHarborHub()
    discard hub.subscribe(1)
    let id = hub.requestAction(1, actionId = 7)
    check hub.route(actionAnswer(id)).len == 1
    check hub.route(actionAnswer(id)).len == 0
    check hub.route(actionAnswer(id + 100)).len == 0

  test "a window that has not subscribed cannot send an action":
    let hub = newAgentHarborHub()
    check hub.requestAction(4, actionId = 1) < 0

  test "a window that leaves, or reloads, is not answered for its actions":
    let hub = newAgentHarborHub()
    discard hub.subscribe(1)
    let left = hub.requestAction(1, actionId = 1)
    hub.unsubscribe(1)
    check hub.route(actionAnswer(left)).len == 0
    discard hub.subscribe(2)
    let reloaded = hub.requestAction(2, actionId = 1)
    discard hub.subscribe(2)                # the page reloaded
    check hub.route(actionAnswer(reloaded)).len == 0

  test "a stopped follower's actions are forgotten":
    let hub = newAgentHarborHub()
    discard hub.subscribe(1)
    let id = hub.requestAction(1, actionId = 1)
    hub.followerStopped()
    check hub.route(actionAnswer(id)).len == 0
