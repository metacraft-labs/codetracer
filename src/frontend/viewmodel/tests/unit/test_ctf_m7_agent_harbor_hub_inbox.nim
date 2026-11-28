## test_ctf_m7_agent_harbor_hub_inbox.nim — CTF-M7, the desktop app's inbox
## (manager decision D92, option B): the main process follows the server's
## inbox once for the whole app, and the hub decides which window receives
## each inbox message.
##
## The rules pinned here:
##   * every subscribed window receives the inbox stream's frames, so a step
##     taken in one window is followed by every other (one walk per user);
##   * an inbox read's and a cursor press's answers reach only the window
##     that asked, under the id that window used, even when two windows
##     used the same id;
##   * an answer of the wrong kind for an id is not delivered (a read's id
##     is never answered by a press's answer);
##   * a window that subscribes late is told each stream's state at once,
##     the lifecycle feed's and the inbox stream's, including a server that
##     does not serve the inbox stream;
##   * a window that leaves, or reloads, is not answered for what it asked
##     before.
##
## No mocks: the hub is pure, and the messages are the real
## `host_messages` values, compared as the IPC text a window decodes.

import std/[sequtils, unittest]
import nim_agents_isonim_viewmodels/agent_harbor/host_messages
import ../../host/agent_harbor_hub

proc changed(version: int): HostMessage =
  HostMessage(kind: hmFrame, stream: hsInbox, event: "changed",
    id: "e1:" & $version, data: """{"reasons":["cursor"],"cursors":[""" &
      """{"name":"default","itemId":"item-a","cursorVersion":""" & $version &
      """}]}""")

proc windowsOf(deliveries: seq[HubDelivery]): seq[int] =
  deliveries.mapIt(it.window)

proc messagesOf(deliveries: seq[HubDelivery]): seq[HostMessage] =
  deliveries.mapIt(decodeHostMessage(it.text))

suite "CTF-M7: the hub routes the inbox (D92 B)":

  test "every subscribed window receives the inbox stream's frames":
    let hub = newAgentHarborHub()
    discard hub.subscribe(3)
    discard hub.subscribe(1)
    let got = hub.route(changed(1))
    check got.windowsOf == @[3, 1]
    check got.messagesOf == @[changed(1), changed(1)]

  test "a read answers only the window that asked, under its own id":
    let hub = newAgentHarborHub()
    discard hub.subscribe(1)
    discard hub.subscribe(2)
    let a = hub.requestInboxRead(1, loadId = 1)
    let b = hub.requestInboxRead(2, loadId = 1)
    check a > 0 and b > 0 and a != b
    let toB = hub.route(HostMessage(kind: hmInboxRead, loadId: b, ok: true,
                                    text: """{"items":[]}"""))
    check toB.windowsOf == @[2]
    check toB.messagesOf[0].kind == hmInboxRead
    check toB.messagesOf[0].loadId == 1
    check toB.messagesOf[0].text == """{"items":[]}"""
    # Answered once: a second answer for the same id goes nowhere.
    check hub.route(HostMessage(kind: hmInboxRead, loadId: b, ok: true,
                                text: "{}")).len == 0
    let toA = hub.route(HostMessage(kind: hmInboxRead, loadId: a, ok: false,
                                    text: "Harbor inbox read failed (HTTP 500)"))
    check toA.windowsOf == @[1]
    check not toA.messagesOf[0].ok

  test "a press answers only the window that pressed, under its own id":
    let hub = newAgentHarborHub()
    discard hub.subscribe(1)
    discard hub.subscribe(2)
    let p1 = hub.requestCursorPost(1, postId = 7)
    let p2 = hub.requestCursorPost(2, postId = 7)
    let toA = hub.route(HostMessage(kind: hmCursorAnswer, loadId: p1, ok: true,
                                    text: """{"cursorVersion":1}"""))
    check toA.windowsOf == @[1]
    check toA.messagesOf[0].kind == hmCursorAnswer
    check toA.messagesOf[0].loadId == 7
    # The other window learns of the step through the stream, not the answer.
    check hub.route(changed(1)).windowsOf == @[1, 2]
    check hub.route(HostMessage(kind: hmCursorAnswer, loadId: p2, ok: true,
                                text: "{}")).windowsOf == @[2]

  test "ids are shared by every kind, and an answer of the wrong kind is dropped":
    let hub = newAgentHarborHub()
    discard hub.subscribe(1)
    let load = hub.requestLoad(1, loadId = 1)
    let read = hub.requestInboxRead(1, loadId = 1)
    let post = hub.requestCursorPost(1, postId = 1)
    check load != read and read != post and load != post
    check hub.route(HostMessage(kind: hmCursorAnswer, loadId: read, ok: true,
                                text: "{}")).len == 0
    check hub.route(HostMessage(kind: hmFleet, loadId: post, ok: true,
                                text: "{}")).len == 0

  test "a window that has not subscribed cannot read or press":
    let hub = newAgentHarborHub()
    check hub.requestInboxRead(5, loadId = 1) == -1
    check hub.requestCursorPost(5, postId = 1) == -1

  test "a window that leaves or reloads is not answered for what it asked":
    let hub = newAgentHarborHub()
    discard hub.subscribe(1)
    discard hub.subscribe(2)
    let read = hub.requestInboxRead(1, loadId = 1)
    let post = hub.requestCursorPost(2, postId = 1)
    hub.unsubscribe(1)
    discard hub.subscribe(2)   # its page reloaded
    check hub.route(HostMessage(kind: hmInboxRead, loadId: read, ok: true,
                                text: "{}")).len == 0
    check hub.route(HostMessage(kind: hmCursorAnswer, loadId: post, ok: true,
                                text: "{}")).len == 0
    check hub.route(changed(1)).windowsOf == @[2]

  test "a late window is told each stream's state, the inbox's included":
    let hub = newAgentHarborHub()
    discard hub.subscribe(1)
    discard hub.route(HostMessage(kind: hmConnected, stream: hsLifecycle))
    discard hub.route(HostMessage(kind: hmConnecting, stream: hsInbox))
    discard hub.route(HostMessage(kind: hmConnected, stream: hsInbox))
    discard hub.route(changed(1))
    check hub.subscribe(2).messagesOf == @[
      HostMessage(kind: hmConnected, stream: hsLifecycle),
      HostMessage(kind: hmConnected, stream: hsInbox)]
    # The lifecycle feed's state does not overwrite the inbox's.
    discard hub.route(HostMessage(kind: hmDisconnected, stream: hsLifecycle,
                                  text: "the feed stalled"))
    check hub.subscribe(3).messagesOf == @[
      HostMessage(kind: hmDisconnected, stream: hsLifecycle,
                  text: "the feed stalled"),
      HostMessage(kind: hmConnected, stream: hsInbox)]

  test "a server without the inbox stream is said to every window, and to late ones":
    let hub = newAgentHarborHub()
    discard hub.subscribe(1)
    let gone = HostMessage(kind: hmStreamGone, stream: hsInbox,
      text: "the server does not serve the inbox stream (HTTP 404): {}")
    check hub.route(gone).windowsOf == @[1]
    check hub.subscribe(2).messagesOf == @[gone]
    # A new follower starts from nothing.
    hub.followerStopped()
    check hub.subscribe(4).len == 0
