## nested_tiling_wire.nim — the nested-tiling protocol's wire format
## (codetracer-pm Nested-Tiling-Protocol.md §6.2, binary framing version 1).
##
## A window manager (the host) and an app with inner tiles (CodeTracer) talk
## over a Unix socket in frames: an 8-byte header — magic `"NT"`, a version
## byte, a type byte, a little-endian u32 payload length of at most 64 KiB —
## then the payload, positional fields with no tags (LEB128 varints, u8, u16,
## length-prefixed UTF-8 strings, counted lists, `0`/`1`-flagged optionals).
##
## This module is the codec both sides use, so the format is written once:
## CodeTracer's endpoint (`headless_app/nested_tiling`) and the ReproOS
## Desktop Shell's host (reprobuild-pm, ROSDSH-M3) import it from this
## package. It is pure — bytes in, messages out — and does no I/O.
##
## The reading rules the spec sets, and where they are kept:
##
##   * a payload longer than the fields a reader knows is read up to those
##     fields and the rest is ignored (a later minor revision appends fields,
##     never reorders or removes them) — `decodePayload`;
##   * a wrong magic, a version this side does not speak, or a length over
##     the limit closes the connection — `FrameReader.next` answers
##     `frClose`;
##   * an unknown type is skipped by its length — `frSkipped`.
##
## Two cases the spec leaves to the reader, decided here: a payload SHORTER
## than its type's fields, and a code outside its table (an op, a direction,
## a handle kind, a result), make the frame malformed. A malformed frame is
## skipped like an unknown type (`frMalformed`), not a reason to close: its
## length was valid, so the stream is still in step.

import std/options

const
  NtMagic* = "NT"
  NtVersion* = 1'u8
    ## The framing version this codec writes and reads.
  NtHeaderBytes* = 8
  NtMaxPayload* = 65_536
    ## The largest payload a frame may announce.
  NtDefaultBudgetMs* = 50
    ## T3: how long a host waits for an app's `answer`.

type
  NtMessageKind* = enum
    ## In the order of their type bytes, 1 to 7 (`typeByteOf`): an object
    ## variant's discriminant starts at 0, so the byte is the ordinal + 1.
    nmHello          ## 1, app → host
    nmWelcome        ## 2, host → app
    nmGesture        ## 3, host → app
    nmAnswer         ## 4, app → host
    nmEnter          ## 5, host → app
    nmPass           ## 6, app → host
    nmBye            ## 7, either

  NtHandleKind* = enum
    hkX11 = 0          ## an X11 window id
    hkXdgForeign = 1   ## a Wayland `xdg-foreign` exported handle
    hkCgWindow = 2     ## a macOS `CGWindowID`
    hkHwnd = 3         ## a Windows `HWND`
    hkMuxPane = 4      ## a multiplexer's pane id (`$TMUX_PANE`)

  NtOp* = enum
    ntoFocus = 1
    ntoMove = 2
    ntoSwap = 3
    ntoResize = 4    ## grow towards the direction
    ntoZoom = 5
    ntoShrink = 6    ## shrink from the direction

  NtDirection* = enum
    ntdNone = 0
    ntdLeft = 1
    ntdRight = 2
    ntdUp = 3
    ntdDown = 4

  NtResult* = enum
    ntrHandled = (0, "handled")
    ntrAtEdge = (1, "at-edge")
    ntrRefused = (2, "refused")

  NtWindow* = object
    handle*: string
    kind*: NtHandleKind

  NtMessage* = object
    case kind*: NtMessageKind
    of nmHello:
      helloVersion*: uint64
      app*: string
      windows*: seq[NtWindow]
      ops*: set[NtOp]
    of nmWelcome:
      welcomeVersion*: uint64
      budgetMs*: uint64
    of nmGesture:
      gestureId*: uint64
      gestureWindow*: string
      gestureOp*: NtOp
      gestureDirection*: NtDirection
      step*: uint64
        ## A percent of the container; 0 is the app's own `resize-step`.
    of nmAnswer:
      answerId*: uint64
      result*: NtResult
      detail*: string
    of nmEnter:
      enterWindow*: string
      fromSide*: NtDirection
      enterAlong*: uint16
        ## A fraction of the window's side, scaled to 0–65 535.
    of nmPass:
      passWindow*: string
      passOp*: NtOp
      passDirection*: NtDirection
      passAlong*: Option[uint16]
    of nmBye:
      discard

  FrameResultKind* = enum
    frNeedMore     ## the buffer does not hold a whole frame yet
    frMessage      ## `message` decoded
    frSkipped      ## a frame of an unknown type, skipped by its length
    frMalformed    ## a known type whose payload could not be read, skipped
    frClose        ## the connection must close; `reason` says why

  FrameResult* = object
    case kind*: FrameResultKind
    of frMessage:
      message*: NtMessage
    of frSkipped, frMalformed:
      typeByte*: uint8
    of frClose:
      reason*: string
    of frNeedMore:
      discard

  FrameReader* = object
    ## Accumulates bytes from a stream and yields whole frames.
    buffer: string
    closed: bool

func typeByteOf*(kind: NtMessageKind): uint8 =
  ## The frame's type byte for `kind`.
  uint8(ord(kind) + 1)

func kindOfTypeByte*(b: uint8): Option[NtMessageKind] =
  ## The message kind a type byte names, or `none` for one this version
  ## does not know.
  if b >= 1 and int(b) <= ord(NtMessageKind.high) + 1:
    some(NtMessageKind(int(b) - 1))
  else:
    none(NtMessageKind)

func `==`*(a, b: NtMessage): bool =
  if a.kind != b.kind: return false
  case a.kind
  of nmHello:
    a.helloVersion == b.helloVersion and a.app == b.app and
      a.windows == b.windows and a.ops == b.ops
  of nmWelcome:
    a.welcomeVersion == b.welcomeVersion and a.budgetMs == b.budgetMs
  of nmGesture:
    a.gestureId == b.gestureId and a.gestureWindow == b.gestureWindow and
      a.gestureOp == b.gestureOp and a.gestureDirection == b.gestureDirection and
      a.step == b.step
  of nmAnswer:
    a.answerId == b.answerId and a.result == b.result and a.detail == b.detail
  of nmEnter:
    a.enterWindow == b.enterWindow and a.fromSide == b.fromSide and
      a.enterAlong == b.enterAlong
  of nmPass:
    a.passWindow == b.passWindow and a.passOp == b.passOp and
      a.passDirection == b.passDirection and a.passAlong == b.passAlong
  of nmBye:
    true

# ---------------------------------------------------------------------------
# Writing
# ---------------------------------------------------------------------------

proc putVarint*(s: var string; v: uint64) =
  ## Unsigned LEB128: seven bits a byte, low bits first.
  var x = v
  while true:
    let b = uint8(x and 0x7F)
    x = x shr 7
    if x == 0:
      s.add char(b)
      return
    s.add char(b or 0x80)

proc putU8(s: var string; v: uint8) = s.add char(v)

proc putU16(s: var string; v: uint16) =
  s.add char(v and 0xFF)
  s.add char(v shr 8)

proc putStr(s: var string; v: string) =
  s.putVarint(uint64(v.len))
  s.add v

func opsBits(ops: set[NtOp]): uint8 =
  for o in ops:
    result = result or (1'u8 shl (ord(o) - 1))

func payloadOf*(m: NtMessage): string =
  ## The payload bytes of `m`, its fields in the spec's order.
  case m.kind
  of nmHello:
    result.putVarint(m.helloVersion)
    result.putStr(m.app)
    result.putVarint(uint64(m.windows.len))
    for w in m.windows:
      result.putStr(w.handle)
      result.putU8(uint8(ord(w.kind)))
    result.putU8(opsBits(m.ops))
  of nmWelcome:
    result.putVarint(m.welcomeVersion)
    result.putVarint(m.budgetMs)
  of nmGesture:
    result.putVarint(m.gestureId)
    result.putStr(m.gestureWindow)
    result.putU8(uint8(ord(m.gestureOp)))
    result.putU8(uint8(ord(m.gestureDirection)))
    result.putVarint(m.step)
  of nmAnswer:
    result.putVarint(m.answerId)
    result.putU8(uint8(ord(m.result)))
    result.putStr(m.detail)
  of nmEnter:
    result.putStr(m.enterWindow)
    result.putU8(uint8(ord(m.fromSide)))
    result.putU16(m.enterAlong)
  of nmPass:
    result.putStr(m.passWindow)
    result.putU8(uint8(ord(m.passOp)))
    result.putU8(uint8(ord(m.passDirection)))
    if m.passAlong.isSome:
      result.putU8(1)
      result.putU16(m.passAlong.get)
    else:
      result.putU8(0)
  of nmBye:
    discard

func frameOf*(typeByte: uint8; payload: string): string =
  ## One frame around `payload`. Raises `ValueError` past `NtMaxPayload`.
  if payload.len > NtMaxPayload:
    raise newException(ValueError, "a nested-tiling payload of " &
      $payload.len & " bytes is over the " & $NtMaxPayload & "-byte limit")
  result = NtMagic
  result.add char(NtVersion)
  result.add char(typeByte)
  let n = uint32(payload.len)
  for i in 0 .. 3:
    result.add char((n shr (8 * i)) and 0xFF)
  result.add payload

func encode*(m: NtMessage): string =
  ## `m` as one frame.
  frameOf(typeByteOf(m.kind), payloadOf(m))

# ---------------------------------------------------------------------------
# Reading
# ---------------------------------------------------------------------------

type
  Cursor = object
    data: string
    at: int
    bad: bool

proc getU8(c: var Cursor): uint8 =
  if c.at >= c.data.len:
    c.bad = true
    return 0
  result = uint8(c.data[c.at])
  inc c.at

proc getU16(c: var Cursor): uint16 =
  let lo = c.getU8
  let hi = c.getU8
  uint16(lo) or (uint16(hi) shl 8)

proc getVarint(c: var Cursor): uint64 =
  var shift = 0
  while true:
    if shift > 63:
      c.bad = true
      return 0
    let b = c.getU8
    if c.bad: return 0
    let bits = uint64(b and 0x7F)
    if shift == 63 and bits > 1:
      c.bad = true    # more than 64 bits
      return 0
    result = result or (bits shl shift)
    if (b and 0x80) == 0:
      return
    shift += 7

proc getStr(c: var Cursor): string =
  let n = c.getVarint
  if c.bad or n > uint64(c.data.len - c.at):
    c.bad = true
    return ""
  result = c.data[c.at ..< c.at + int(n)]
  c.at += int(n)

proc getEnum[T: enum](c: var Cursor; v: uint8): T =
  if int(v) < ord(T.low) or int(v) > ord(T.high):
    c.bad = true
    return T.low
  T(v)

proc decodePayload*(kind: NtMessageKind; payload: string): Option[NtMessage] =
  ## The message of type `kind` in `payload`, read up to the fields this
  ## version knows (anything after them is ignored); `none` when the payload
  ## is shorter than those fields or holds a code outside its table.
  var c = Cursor(data: payload)
  var m: NtMessage
  case kind
  of nmHello:
    m = NtMessage(kind: nmHello)
    m.helloVersion = c.getVarint
    m.app = c.getStr
    let n = c.getVarint
    if not c.bad and n > uint64(payload.len):
      c.bad = true    # a count no payload of this size can hold
    if not c.bad:
      for _ in 0'u64 ..< n:
        let h = c.getStr
        let k = getEnum[NtHandleKind](c, c.getU8)
        if c.bad: break
        m.windows.add NtWindow(handle: h, kind: k)
    let bits = c.getU8
    for o in NtOp:
      if (bits and (1'u8 shl (ord(o) - 1))) != 0:
        m.ops.incl o
  of nmWelcome:
    m = NtMessage(kind: nmWelcome)
    m.welcomeVersion = c.getVarint
    m.budgetMs = c.getVarint
  of nmGesture:
    m = NtMessage(kind: nmGesture)
    m.gestureId = c.getVarint
    m.gestureWindow = c.getStr
    m.gestureOp = getEnum[NtOp](c, c.getU8)
    m.gestureDirection = getEnum[NtDirection](c, c.getU8)
    m.step = c.getVarint
  of nmAnswer:
    m = NtMessage(kind: nmAnswer)
    m.answerId = c.getVarint
    m.result = getEnum[NtResult](c, c.getU8)
    m.detail = c.getStr
  of nmEnter:
    m = NtMessage(kind: nmEnter)
    m.enterWindow = c.getStr
    m.fromSide = getEnum[NtDirection](c, c.getU8)
    m.enterAlong = c.getU16
  of nmPass:
    m = NtMessage(kind: nmPass)
    m.passWindow = c.getStr
    m.passOp = getEnum[NtOp](c, c.getU8)
    m.passDirection = getEnum[NtDirection](c, c.getU8)
    let flag = c.getU8
    case flag
    of 0: discard
    of 1: m.passAlong = some(c.getU16)
    else: c.bad = true
  of nmBye:
    m = NtMessage(kind: nmBye)
  if c.bad: none(NtMessage) else: some(m)

proc feed*(r: var FrameReader; bytes: string) =
  ## Bytes as they arrive; frames are taken with `next`.
  if not r.closed:
    r.buffer.add bytes

func isClosed*(r: FrameReader): bool = r.closed

func buffered*(r: FrameReader): int = r.buffer.len

proc next*(r: var FrameReader): FrameResult =
  ## The next whole frame in the buffer. After `frClose` the reader stays
  ## closed and answers `frClose` again.
  if r.closed:
    return FrameResult(kind: frClose, reason: "the connection is closed")
  if r.buffer.len >= 2 and r.buffer[0 .. 1] != NtMagic or
     r.buffer.len == 1 and r.buffer[0] != NtMagic[0]:
    r.closed = true
    return FrameResult(kind: frClose, reason: "a frame without the NT magic")
  if r.buffer.len >= 3 and uint8(r.buffer[2]) != NtVersion:
    r.closed = true
    return FrameResult(kind: frClose, reason: "framing version " &
      $uint8(r.buffer[2]) & " is not spoken here (version " & $NtVersion & ")")
  if r.buffer.len < NtHeaderBytes:
    return FrameResult(kind: frNeedMore)
  var length = 0'u64
  for i in 0 .. 3:
    length = length or (uint64(uint8(r.buffer[4 + i])) shl (8 * i))
  if length > uint64(NtMaxPayload):
    r.closed = true
    return FrameResult(kind: frClose, reason: "a frame announces " & $length &
      " payload bytes, over the " & $NtMaxPayload & "-byte limit")
  let total = NtHeaderBytes + int(length)
  if r.buffer.len < total:
    return FrameResult(kind: frNeedMore)
  let typeByte = uint8(r.buffer[3])
  let payload = r.buffer[NtHeaderBytes ..< total]
  r.buffer = r.buffer[total .. ^1]
  let kind = kindOfTypeByte(typeByte)
  if kind.isNone:
    return FrameResult(kind: frSkipped, typeByte: typeByte)
  let m = decodePayload(kind.get, payload)
  if m.isNone:
    return FrameResult(kind: frMalformed, typeByte: typeByte)
  FrameResult(kind: frMessage, message: m.get)
