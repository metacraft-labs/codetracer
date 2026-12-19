## nested_tiling_host.nim — THE TERMINAL'S NESTED-TILING CONNECTION
## (Nested-Tiling-Protocol §6, PLAT-98): the socket a window manager or a
## multiplexer advertised, on this side of the TUI's SDK line.
##
## Owns: connecting (`startNestedTiling`), reading what the host sent each
## turn (`pumpNestedTiling`), answering a `gesture` in time, and the
## descriptor the main loop waits on (`nestedWakeFds`).
##
## Refuses to own: what a gesture means for the layout (`app/runtime`'s
## `nestedDecisionOf` / `actOnNestedDecision` / `enterFromNested`, which
## see no socket), and the wire (`ct_docking_layout/nested_tiling_wire`).
## The socket client is `viewmodel/host/nested_tiling_socket`, a host
## capability, so it is reached from here and not from `app/`
## (ci/test/sdk-facade-boundary.sh: `app/` is a declared SDK consumer,
## `host/` is not).

import std/options

import ct_docking_layout/layout_gestures   # `Direction`, `NestedOp`
import headless_app/nested_tiling
import ../../viewmodel/host/nested_tiling_socket
import ../app/runtime

export nested_tiling_socket   # the client, `close` and `isOpen` for the main loop

proc answerNestedGesture*(rt: TuiRuntime; client: NestedTilingClient;
                          ev: NestedEvent; nowMs: int64): bool =
  ## Nested-Tiling-Protocol §6.2: the window manager's `gesture`, decided by
  ## the runtime, answered, and acted on only when the answer is `handled`
  ## in time. True when the layout or the focus changed.
  let decision = rt.nestedDecisionOf(ev)
  if not client.answer(ev, decision, nowMs):
    return false
  rt.actOnNestedDecision(decision)

proc startNestedTiling*(rt: TuiRuntime; path = advertisedSocket();
                        windows = terminalWindowsFromEnv()): NestedTilingClient =
  ## Connect to the socket a window manager or multiplexer advertised
  ## (`NESTED_TILING_SOCKET`), registering this terminal's window by the
  ## handle its host knows it by. Nil — and the terminal as before — when
  ## nothing is advertised, no handle is known, or the socket is not there.
  if path.len == 0 or windows.len == 0:
    return nil
  let connected = connectNestedTiling("codetracer", windows, path = path)
  if connected.isNone:
    return nil
  let client = connected.get
  rt.nestedPass = proc(op: NestedOp; dir: Direction): bool =
    client.pass(client.endpoint.windows[0].handle, op, some(dir))
  client

proc pumpNestedTiling*(rt: TuiRuntime; client: NestedTilingClient;
                      nowMs: int64): bool =
  ## What the window manager sent since the last turn: its gestures answered
  ## (and acted on when handled in time), focus entering, the connection
  ## ending. True when the screen changed.
  if client.isNil:
    return false
  for ev in client.poll(nowMs):
    case ev.kind
    of neGesture:
      if rt.answerNestedGesture(client, ev, nowMs): result = true
    of neEnter:
      if rt.enterFromNested(ev): result = true
    of neBye, neClosed:
      rt.nestedPass = nil
    of neWelcome:
      discard

proc nestedWakeFds*(client: NestedTilingClient): seq[cint] =
  if client.isNil or not client.isOpen: @[] else: @[cint(client.fd)]
