## index/nested_tiling_main.nim — the desktop as a nested-tiling app
## (Nested-Tiling-Protocol §6; PLAT-98 deliverable 3): the Electron main
## process holds the `NESTED_TILING_SOCKET` connection, the renderer holds
## the layout.
##
## The main process connects when the window's contents are live, registers
## the window by the handle the window manager knows it by — on Linux/X11
## the window id Electron's `getNativeWindowHandle` holds (Wayland, macOS
## and Windows registrations come with their hosts) — and runs the protocol
## state machine (`headless_app/nested_tiling`, the same the terminal runs):
##
##   * a host's `gesture` goes to the renderer, which decides it over its
##     GoldenLayout tree (`CODETRACER::nested-gesture`) and answers with the
##     protocol result (`CODETRACER::nested-decision`); the main process
##     answers the host, and only when the answer is `handled` in time does
##     it tell the renderer to act (`CODETRACER::nested-apply`) — so a late
##     answer is `at-edge` and nothing moves after the host has acted;
##   * `enter` is forwarded (`CODETRACER::nested-enter`);
##   * the renderer's own chord at its edge comes back as
##     `CODETRACER::nested-pass` and goes out as `pass`;
##   * whether a host is connected is told to the renderer
##     (`CODETRACER::nested-connected`), so it passes only then.
##
## With no variable, no handle, or no socket listening, nothing happens.

import std/[jsffi, options, strutils, tables]

import ct_docking_layout/layout_gestures
import ../headless_app/nested_tiling
import ./electron_vars
import ../../common/ct_logging

proc envValue(name: cstring): cstring {.importjs:
  "(function(n) { const v = process.env[n]; return v === undefined ? '' : v; })(#)".}
proc platformName(): cstring {.importjs: "(process.platform)".}
proc nowMs(): float {.importjs: "Date.now()".}
proc connectUnix(path: cstring): JsObject {.importjs:
  "(require('net').createConnection(#))".}
proc bufferOfBytes(bytes: seq[int]): JsObject {.importjs: "(Buffer.from(#))".}
proc bufferLen(b: JsObject): int {.importjs: "(#).length".}
proc bufferByte(b: JsObject; i: int): int {.importjs: "(#)[#]".}
proc windowXid(win: JsObject): float {.importjs: """
  (function(w) {
    try {
      const h = w.getNativeWindowHandle();
      return (h && h.length >= 4) ? h.readUInt32LE(0) : 0;
    } catch (e) { return 0; }
  })(#)""".}

var
  nestedEndpoint: NestedTilingEndpoint
  nestedSocket: JsObject = nil
  nestedWindow: JsObject = nil
  nestedGestures = initTable[int, NestedEvent]()
  nestedNextId = 0

proc bytesOf(buf: JsObject): string =
  ## A Buffer's bytes, one char each (never decoded as text).
  let n = bufferLen(buf)
  result = newStringOfCap(n)
  for i in 0 ..< n:
    result.add char(bufferByte(buf, i))

proc flushNested() =
  if nestedSocket.isNil:
    return
  let bytes = nestedEndpoint.takeOutgoing
  if bytes.len == 0:
    return
  var arr = newSeq[int](bytes.len)
  for i, c in bytes:
    arr[i] = ord(c)
  discard nestedSocket.write(bufferOfBytes(arr))

proc tellRenderer(event: cstring; payload: JsObject) =
  if not nestedWindow.isNil:
    nestedWindow.webContents.send(event, payload)

proc endNested(reason: string) =
  if nestedSocket.isNil:
    return
  infoPrint "nested-tiling: ", reason
  let s = nestedSocket
  nestedSocket = nil
  nestedGestures.clear()
  try: discard s.destroy() except CatchableError: discard
  tellRenderer(cstring"CODETRACER::nested-connected", js{connected: false})

proc onNestedBytes(buf: JsObject) =
  let now = int64(nowMs())
  for ev in nestedEndpoint.receive(bytesOf(buf), now):
    case ev.kind
    of neWelcome:
      tellRenderer(cstring"CODETRACER::nested-connected", js{connected: true})
    of neGesture:
      # The renderer is told an id of its own: a host's ids are u64, and a
      # renderer's number cannot carry every one of them.
      inc nestedNextId
      nestedGestures[nestedNextId] = ev
      let m = ev.message
      tellRenderer(cstring"CODETRACER::nested-gesture",
        js{id: nestedNextId, op: ord(m.gestureOp),
           direction: ord(m.gestureDirection), step: int(m.step)})
    of neEnter:
      let m = ev.message
      tellRenderer(cstring"CODETRACER::nested-enter",
        js{fromSide: ord(m.fromSide), along: int(m.enterAlong)})
    of neBye, neClosed:
      endNested(if ev.kind == neBye: "the host said bye" else: ev.reason)
      return
  flushNested()

proc startNestedTilingMain*(win: JsObject) =
  ## Connect to the advertised socket for `win`, once its contents are live.
  if not nestedSocket.isNil:
    return
  let path = $envValue(cstring"NESTED_TILING_SOCKET")
  if path.len == 0 or $platformName() != "linux":
    return
  let xid = windowXid(win)
  if xid <= 0:
    return
  nestedWindow = win
  nestedEndpoint = initNestedTilingEndpoint("codetracer",
    @[NtWindow(handle: "0x" & toHex(int64(xid)).strip(trailing = false,
                                                       chars = {'0'}).toLowerAscii,
               kind: hkX11)])
  let s = connectUnix(cstring(path))
  nestedSocket = s
  s.on(cstring"connect", proc() =
    nestedEndpoint.start()
    flushNested())
  s.on(cstring"data", proc(buf: JsObject) = onNestedBytes(buf))
  s.on(cstring"error", proc(e: JsObject) = endNested("the socket failed"))
  s.on(cstring"close", proc() = endNested("the host closed the connection"))

proc onNestedDecision*(sender: JsObject; response: JsObject) =
  ## `CODETRACER::nested-decision` {id, result, detail}: answer the host, and
  ## tell the renderer to act when the answer is `handled` in time.
  let id = response.id.to(int)
  if not nestedGestures.hasKey(id) or nestedSocket.isNil:
    return
  let ev = nestedGestures[id]
  nestedGestures.del(id)
  let code = response.result.to(int)
  let decision = GestureDecision(
    result: (if code in 0 .. 2: NtResult(code) else: ntrRefused),
    detail: (if response.detail.isUndefined: ""
             else: $response.detail.to(cstring)))
  let act = nestedEndpoint.answerGesture(ev, decision, int64(nowMs()))
  flushNested()
  if act:
    tellRenderer(cstring"CODETRACER::nested-apply", js{id: id})

proc onNestedPass*(sender: JsObject; response: JsObject) =
  ## `CODETRACER::nested-pass` {op, direction}: the renderer's own chord at
  ## its edge, for the host to continue.
  if nestedSocket.isNil or nestedEndpoint.windows.len == 0:
    return
  let op = response.op.to(int)
  let dir = response.direction.to(int)
  if op notin 1 .. 6 or dir notin 0 .. 4:
    return
  let nop = nestedOpOf(NtOp(op))
  let d = directionOf(NtDirection(dir))
  discard nestedEndpoint.passOutwards(nestedEndpoint.windows[0].handle, nop, d)
  flushNested()
