## host/nested_tiling_socket.nim — the `NESTED_TILING_SOCKET` client
## (Nested-Tiling-Protocol.md §6.1; PLAT-98 deliverable 2).
##
## A host that tiles CodeTracer's windows (the ReproOS Desktop Shell `rds`,
## a multiplexer) advertises a Unix-domain socket in the environment of what
## it launches. This module connects to it and moves bytes between the
## socket and the ViewModel endpoint (`headless_app/nested_tiling`), which
## does everything else. With no variable, or a socket that does not answer,
## there is no client and CodeTracer behaves exactly as without a host.
##
## Non-blocking: `poll` reads what has arrived and returns the events it
## completes, so a front end calls it from its own loop (and can wait on
## `fd`); writes are a handful of bytes and go out at once.
##
## Native only (POSIX sockets), like every module in this directory.

import std/[nativesockets, net, options, os, posix]

import ct_docking_layout/[layout_model, layout_gestures]
import ../../headless_app/nested_tiling

export nested_tiling

const NestedTilingSocketVar* = "NESTED_TILING_SOCKET"

type
  NestedTilingClient* = ref object
    socket: Socket
    endpoint*: NestedTilingEndpoint
    closedReason*: string
      ## Why the client closed, or "" while it is open.
    lastPollMs: int64
      ## When `poll` last ran. Bytes found now arrived at the earliest then,
      ## so a gesture's budget is counted from it: an app that did not poll
      ## for longer than the budget (hung, or busy) sees its gestures as late
      ## and does not act on them after the host has.

proc terminalWindowsFromEnv*(): seq[NtWindow] =
  ## The handle a terminal app's window is known to its host by (§6.1): a
  ## multiplexer's pane (`$TMUX_PANE`) when one tiles it, else the terminal
  ## emulator's X11 window (`$WINDOWID`). Empty when neither is known.
  let pane = getEnv("TMUX_PANE")
  if pane.len > 0:
    return @[NtWindow(handle: pane, kind: hkMuxPane)]
  let window = getEnv("WINDOWID")
  if window.len > 0:
    return @[NtWindow(handle: window, kind: hkX11)]

proc advertisedSocket*(): string =
  ## The socket path a host advertised, or "".
  getEnv(NestedTilingSocketVar)

func isOpen*(c: NestedTilingClient): bool =
  not c.isNil and c.closedReason.len == 0

proc fd*(c: NestedTilingClient): SocketHandle =
  ## The socket, for a front end's own wait.
  c.socket.getFd

proc shut(c: NestedTilingClient; reason: string) =
  if c.closedReason.len == 0:
    c.closedReason = reason
    try: c.socket.close() except CatchableError: discard

proc flush*(c: NestedTilingClient) =
  ## Write what the endpoint queued.
  if not c.isOpen:
    return
  let bytes = c.endpoint.takeOutgoing
  if bytes.len == 0:
    return
  try:
    c.socket.send(bytes)
  except OSError as e:
    c.shut("the host's socket refused a write: " & e.msg)

proc connectNestedTiling*(app: string; windows: seq[NtWindow];
                          ops = AllNestedOps;
                          path = advertisedSocket()): Option[NestedTilingClient] =
  ## Connect and greet the host (`hello`). `none` when no host advertised a
  ## socket or it cannot be reached: the protocol is never required.
  if path.len == 0:
    return none(NestedTilingClient)
  var s: Socket
  try:
    s = newSocket(Domain.AF_UNIX, SockType.SOCK_STREAM, Protocol.IPPROTO_IP,
                  buffered = false)
    s.connectUnix(path)
  except OSError:
    if not s.isNil:
      try: s.close() except CatchableError: discard
    return none(NestedTilingClient)
  s.getFd.setBlocking(false)
  let c = NestedTilingClient(socket: s,
                             endpoint: initNestedTilingEndpoint(app, windows, ops))
  c.endpoint.start()
  c.flush()
  if not c.isOpen:
    return none(NestedTilingClient)
  some(c)

proc poll*(c: NestedTilingClient; nowMs: int64): seq[NestedEvent] =
  ## Read what the host has sent so far, without waiting; the events it
  ## completes, stamped with the earliest moment they can have arrived (the
  ## previous poll). The host closing the socket is `neClosed`.
  if not c.isOpen:
    return
  let since = if c.lastPollMs > 0: min(c.lastPollMs, nowMs) else: nowMs
  c.lastPollMs = nowMs
  var buffer = newString(4096)
  while true:
    let n = recv(c.socket.getFd, addr buffer[0], buffer.len.cint, 0'i32)
    if n > 0:
      result.add c.endpoint.receive(buffer[0 ..< n], since)
      if c.endpoint.state == ntsClosed:
        for ev in result:
          if ev.kind in {neClosed, neBye}:
            c.shut(if ev.kind == neBye: "the host said bye" else: ev.reason)
        return
    elif n == 0:
      c.shut("the host closed the connection")
      result.add NestedEvent(kind: neClosed, reason: c.closedReason,
                             receivedMs: nowMs)
      return
    else:
      let err = osLastError()
      if err.int32 in [EAGAIN, EWOULDBLOCK]:
        return
      if err.int32 == EINTR:
        continue
      c.shut("reading the host's socket failed: " & osErrorMsg(err))
      result.add NestedEvent(kind: neClosed, reason: c.closedReason,
                             receivedMs: nowMs)
      return

proc answer*(c: NestedTilingClient; gesture: NestedEvent;
             decision: GestureDecision; nowMs: int64): bool =
  ## Answer a `gesture` and write it; whether the front end may act
  ## (`answerGesture`).
  if not c.isOpen:
    return false
  result = c.endpoint.answerGesture(gesture, decision, nowMs)
  c.flush()

proc pass*(c: NestedTilingClient; window: string; op: NestedOp;
           dir: Option[Direction]; along = none(float)): bool =
  ## Ask the host to continue an op outwards (`pass`) and write it.
  if not c.isOpen:
    return false
  result = c.endpoint.passOutwards(window, op, dir, along)
  c.flush()

proc close*(c: NestedTilingClient) =
  ## Say `bye` and close.
  if not c.isOpen:
    return
  c.endpoint.sayBye()
  c.flush()
  c.shut("closed by the app")
