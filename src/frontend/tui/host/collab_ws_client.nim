## collab_ws_client.nim — Non-blocking native RFC 6455 WebSocket client for
## CodeTracer's cross-surface collaboration room hub (`ct host`).
##
## Shared by all three native surfaces built on `codetracer-tui`:
##   - Standalone terminal TUI (`--collab-join <url> --collab-surface tui`)
##   - Neovim (`--pane-server` + `session/collab-join` with surface `"nvim"`)
##   - Emacs  (`--pane-server` + `session/collab-join` with surface `"emacs"`)

when defined(js):
  {.error: "collab_ws_client.nim is native-only".}

import std/[base64, json, net, nativesockets, options, posix, random, sets,
            strutils, times, uri]

type
  CollabPeer* = object
    clientId*: string
    displayName*: string
    surface*: string
    role*: string
    following*: bool

  CollabPosition* = object
    tick*: uint64
    rrTicks*: uint64
    file*: string
    line*: int
    frameId*: int
    functionName*: string

  NativeCollabClient* = ref object
    sock*: Socket
    fd*: cint
    connected*: bool
    roomId*: string
    wsUrl*: string
    joinUrl*: string
    clientId*: string
    displayName*: string
    surface*: string
    following*: bool
    revision*: int
    seqNum*: int
    participants*: seq[CollabPeer]
    latestSharedPosition*: Option[CollabPosition]
    seenOpIds*: HashSet[string]
    recvBuf*: string
    fragBuf*: string
    lastError*: string
    applyingRemote*: bool
    lastRemoteTick*: int64
    lastRemoteAtMs*: int64
    statusDirty*: bool
    rng*: Rand

proc collabNowMs*(): int64 =
  int64(epochTime() * 1000.0)

proc surfaceDisplayLabel*(surface: string): string =
  case surface.toLowerAscii()
  of "desktop": "Desktop"
  of "web": "Web"
  of "vscode", "vs-code", "vs_code": "VS Code"
  of "tui": "TUI"
  of "nvim", "neovim": "Neovim"
  of "emacs": "Emacs"
  else:
    if surface.len > 0: surface else: "Peer"

proc normalizeCollabUrl*(rawUrl: string): tuple[ok: bool, host: string, port: int,
                                                 pathAndQuery: string, roomId: string,
                                                 wsUrl: string, joinUrl: string, err: string] =
  let trimmed = rawUrl.strip()
  if trimmed.len == 0:
    return (false, "", 0, "", "", "", "", "empty collaboration URL")
  var parsed: Uri
  try:
    parsed = parseUri(trimmed)
  except CatchableError as e:
    return (false, "", 0, "", "", "", "", "invalid URL: " & e.msg)
  let scheme = parsed.scheme.toLowerAscii()
  if scheme notin ["ws", "http"]:
    return (false, "", 0, "", "", "", "", "unsupported scheme '" & scheme & "' (expected ws:// or http://)")
  let host = if parsed.hostname.len > 0: parsed.hostname else: "127.0.0.1"
  var port = if scheme == "http": 80 else: 80
  if parsed.port.len > 0:
    try:
      port = parseInt(parsed.port)
    except ValueError:
      return (false, "", 0, "", "", "", "", "invalid port: " & parsed.port)
  var path = parsed.path
  var roomId = "live"
  if path.startsWith("/collab/ws/"):
    roomId = path["/collab/ws/".len .. ^1].split('/')[0]
  elif path.startsWith("/collab/join/"):
    roomId = path["/collab/join/".len .. ^1].split('/')[0]
    path = "/collab/ws/" & roomId
  else:
    path = "/collab/ws/" & roomId
  let queryPart = if parsed.query.len > 0: "?" & parsed.query else: ""
  let pathAndQuery = path & queryPart
  let wsUrl = "ws://" & host & ":" & $port & pathAndQuery
  let joinUrl = "http://" & host & ":" & $port & "/collab/join/" & roomId & queryPart
  (true, host, port, pathAndQuery, roomId, wsUrl, joinUrl, "")

proc randomHex(rng: var Rand; nBytes: int): string =
  const Hex = "0123456789abcdef"
  result = newStringOfCap(nBytes * 2)
  for _ in 0 ..< nBytes:
    let b = rng.rand(255)
    result.add Hex[(b shr 4) and 0xF]
    result.add Hex[b and 0xF]

proc randomBase64Key(rng: var Rand): string =
  var bytes = newString(16)
  for i in 0 ..< 16:
    bytes[i] = char(rng.rand(255))
  encode(bytes)

proc setNonBlocking(fd: cint) =
  let flags = fcntl(fd, F_GETFL, 0)
  if flags >= 0:
    discard fcntl(fd, F_SETFL, flags or O_NONBLOCK)

proc sendAllBytes(fd: cint; data: string): bool =
  if fd < 0:
    return false
  var off = 0
  var retries = 0
  while off < data.len:
    let n = posix.send(SocketHandle(fd), unsafeAddr data[off], data.len - off, MSG_NOSIGNAL)
    if n > 0:
      off += n
      retries = 0
    elif n < 0 and (errno == EINTR or errno == EAGAIN or errno == EWOULDBLOCK):
      inc retries
      if retries > 50:
        return false
      var ts = Timespec(tv_sec: posix.Time(0), tv_nsec: 1_000_000)
      discard nanosleep(ts, ts)
    else:
      return false
  true

proc encodeClientFrame(rng: var Rand; opcode: byte; payload: string): string =
  let plen = payload.len
  var header = newStringOfCap(14 + plen)
  header.add char(0x80'u8 or (opcode and 0x0F'u8))
  if plen < 126:
    header.add char(0x80'u8 or byte(plen))
  elif plen <= 65535:
    header.add char(0x80'u8 or 126'u8)
    header.add char(byte((plen shr 8) and 0xFF))
    header.add char(byte(plen and 0xFF))
  else:
    header.add char(0x80'u8 or 127'u8)
    let ulen = uint64(plen)
    for shift in countdown(56, 0, 8):
      header.add char(byte((ulen shr shift) and 0xFF'u64))
  var mask: array[4, byte]
  for i in 0 ..< 4:
    mask[i] = byte(rng.rand(255))
    header.add char(mask[i])
  for i in 0 ..< plen:
    header.add char(byte(payload[i]) xor mask[i and 3])
  header

proc sendJson*(c: NativeCollabClient; node: JsonNode): bool =
  if c.isNil or not c.connected or c.fd < 0:
    return false
  let frame = encodeClientFrame(c.rng, 0x1'u8, $node)
  if not sendAllBytes(c.fd, frame):
    c.connected = false
    c.lastError = "room socket write failed"
    c.statusDirty = true
    return false
  true

proc close*(c: NativeCollabClient) =
  if c.isNil:
    return
  if c.connected and c.fd >= 0:
    discard sendAllBytes(c.fd, encodeClientFrame(c.rng, 0x8'u8, ""))
  c.connected = false
  if not c.sock.isNil:
    try: c.sock.close()
    except CatchableError: discard
    c.sock = nil
  c.fd = -1
  c.statusDirty = true

proc connectCollabRoom*(rawUrl: string; surface = "tui"; displayName = "";
                        tracePath = ""): NativeCollabClient =
  var rng = initRand(int64(epochTime() * 1_000_000.0) xor int64(getpid()))
  let normSurf = if surface.len > 0: surface.toLowerAscii() else: "tui"
  let name = if displayName.len > 0: displayName else: surfaceDisplayLabel(normSurf)
  let cid = normSurf & "-" & randomHex(rng, 3)

  result = NativeCollabClient(
    fd: -1,
    connected: false,
    clientId: cid,
    displayName: name,
    surface: normSurf,
    following: true,
    seenOpIds: initHashSet[string](),
    lastRemoteTick: -1,
    rng: rng
  )

  let parsed = normalizeCollabUrl(rawUrl)
  if not parsed.ok:
    result.lastError = parsed.err
    return

  result.roomId = parsed.roomId
  result.wsUrl = parsed.wsUrl
  result.joinUrl = parsed.joinUrl

  try:
    let sock = newSocket()
    sock.connect(parsed.host, Port(parsed.port), timeout = 3000)
    let key = randomBase64Key(result.rng)
    let req =
      "GET " & parsed.pathAndQuery & " HTTP/1.1\r\n" &
      "Host: " & parsed.host & ":" & $parsed.port & "\r\n" &
      "Upgrade: websocket\r\n" &
      "Connection: Upgrade\r\n" &
      "Sec-WebSocket-Key: " & key & "\r\n" &
      "Sec-WebSocket-Version: 13\r\n" &
      "\r\n"
    sock.send(req)

    # Read HTTP 101 response headers (may include trailing WS bytes after \r\n\r\n).
    var headerBuf = ""
    var ch = newString(1)
    while headerBuf.len < 8192:
      let n = sock.recv(ch, 1, timeout = 3000)
      if n <= 0:
        break
      headerBuf.add ch[0]
      if headerBuf.endsWith("\r\n\r\n"):
        break
    if not headerBuf.startsWith("HTTP/1.1 101"):
      let firstLine = headerBuf.split("\r\n")[0]
      sock.close()
      result.lastError = "websocket upgrade refused: " & firstLine
      return

    result.sock = sock
    result.fd = cint(sock.getFd())
    setNonBlocking(result.fd)
    result.connected = true
    result.statusDirty = true

    discard result.sendJson(%*{
      "type": "hello",
      "clientId": result.clientId,
      "displayName": result.displayName,
      "surface": result.surface,
      "tracePath": tracePath,
      "following": result.following
    })
  except CatchableError as e:
    result.lastError = "connect failed: " & e.msg
    result.connected = false

proc sockFd*(c: NativeCollabClient): cint =
  if c.isNil or not c.connected: -1 else: c.fd

proc parseParticipants(arr: JsonNode): seq[CollabPeer] =
  if arr.isNil or arr.kind != JArray:
    return @[]
  for item in arr:
    if item.kind != JObject: continue
    result.add CollabPeer(
      clientId: item{"clientId"}.getStr(""),
      displayName: item{"displayName"}.getStr(""),
      surface: item{"surface"}.getStr("web"),
      role: item{"role"}.getStr("driver"),
      following: item{"following"}.getBool(true)
    )

proc parsePosition*(node: JsonNode): Option[CollabPosition] =
  if node.isNil or node.kind != JObject:
    return none(CollabPosition)
  let tick = uint64(max(0, node{"rrTicks"}.getBiggestInt(node{"tick"}.getBiggestInt(0))))
  let line = node{"line"}.getInt(0)
  let file = node{"file"}.getStr("")
  if tick == 0'u64 and line <= 0 and file.len == 0:
    return none(CollabPosition)
  some(CollabPosition(
    tick: tick,
    rrTicks: tick,
    file: file,
    line: line,
    frameId: node{"frameId"}.getInt(0),
    functionName: node{"function"}.getStr("")
  ))

proc markSeenOp*(c: NativeCollabClient; opId: string): bool =
  if opId.len == 0:
    return true
  if opId in c.seenOpIds:
    return false
  if c.seenOpIds.len > 1500:
    c.seenOpIds.clear()
  c.seenOpIds.incl opId
  true

proc drainSocket(c: NativeCollabClient) =
  if c.isNil or not c.connected or c.fd < 0:
    return
  var tmp = newString(8192)
  while true:
    let n = posix.recv(SocketHandle(c.fd), addr tmp[0], tmp.len, 0'i32)
    if n > 0:
      c.recvBuf.add tmp[0 ..< n]
    elif n == 0:
      c.connected = false
      c.lastError = "room closed by server"
      c.statusDirty = true
      break
    else:
      if errno == EAGAIN or errno == EWOULDBLOCK or errno == EINTR:
        break
      c.connected = false
      c.lastError = "room socket read error"
      c.statusDirty = true
      break

proc popFrame(c: NativeCollabClient): Option[tuple[fin: bool, opcode: byte, payload: string]] =
  if c.recvBuf.len < 2:
    return none(tuple[fin: bool, opcode: byte, payload: string])
  let b0 = byte(c.recvBuf[0])
  let b1 = byte(c.recvBuf[1])
  let fin = (b0 and 0x80'u8) != 0'u8
  let opcode = b0 and 0x0F'u8
  let masked = (b1 and 0x80'u8) != 0'u8
  var plen = uint64(b1 and 0x7F'u8)
  var pos = 2
  if plen == 126'u64:
    if c.recvBuf.len < pos + 2:
      return none(tuple[fin: bool, opcode: byte, payload: string])
    plen = (uint64(byte(c.recvBuf[pos])) shl 8) or uint64(byte(c.recvBuf[pos + 1]))
    pos += 2
  elif plen == 127'u64:
    if c.recvBuf.len < pos + 8:
      return none(tuple[fin: bool, opcode: byte, payload: string])
    plen = 0'u64
    for i in 0 ..< 8:
      plen = (plen shl 8) or uint64(byte(c.recvBuf[pos + i]))
    pos += 8
  var maskKey: array[4, byte]
  if masked:
    if c.recvBuf.len < pos + 4:
      return none(tuple[fin: bool, opcode: byte, payload: string])
    for i in 0 ..< 4:
      maskKey[i] = byte(c.recvBuf[pos + i])
    pos += 4
  let total = pos + int(plen)
  if c.recvBuf.len < total:
    return none(tuple[fin: bool, opcode: byte, payload: string])
  var payload = c.recvBuf[pos ..< total]
  if masked:
    for i in 0 ..< payload.len:
      payload[i] = char(byte(payload[i]) xor maskKey[i and 3])
  c.recvBuf = c.recvBuf[total .. ^1]
  some((fin, opcode, payload))

proc pollMessages*(c: NativeCollabClient): seq[JsonNode] =
  if c.isNil or not c.connected:
    return @[]
  c.drainSocket()
  while true:
    let f = c.popFrame()
    if f.isNone:
      break
    let frame = f.get
    case frame.opcode
    of 0x1'u8, 0x0'u8: # Text or continuation
      c.fragBuf.add frame.payload
      if frame.fin:
        let text = c.fragBuf
        c.fragBuf.setLen(0)
        try:
          let msg = parseJson(text)
          if msg.kind == JObject:
            let msgType = msg{"type"}.getStr("")
            if msgType == "presence":
              c.participants = parseParticipants(msg{"participants"})
              c.statusDirty = true
            elif msgType == "snapshot":
              c.participants = parseParticipants(msg{"participants"})
              c.revision = msg{"revision"}.getInt(c.revision)
              c.statusDirty = true
            result.add msg
        except CatchableError:
          discard
    of 0x9'u8: # Ping -> Pong
      discard sendAllBytes(c.fd, encodeClientFrame(c.rng, 0xA'u8, frame.payload))
    of 0x8'u8: # Close
      c.connected = false
      c.statusDirty = true
      break
    else:
      discard

proc emitOp*(c: NativeCollabClient; kind: string; payload: JsonNode): bool =
  if c.isNil or not c.connected or c.applyingRemote:
    return false
  if kind == "position":
    let tick = payload{"rrTicks"}.getBiggestInt(payload{"tick"}.getBiggestInt(-1))
    if tick == c.lastRemoteTick and (collabNowMs() - c.lastRemoteAtMs) < 1500:
      return false
    c.latestSharedPosition = parsePosition(payload)
    if not c.following:
      c.following = true
      c.statusDirty = true
      discard c.sendJson(%*{
        "type": "awareness",
        "clientId": c.clientId,
        "surface": c.surface,
        "following": true
      })
  inc c.seqNum
  let opId = c.clientId & ":" & $c.seqNum
  discard c.markSeenOp(opId)
  c.sendJson(%*{
    "type": "op",
    "opId": opId,
    "actorId": c.clientId,
    "surface": c.surface,
    "seq": c.seqNum,
    "kind": kind,
    "payload": payload
  })

proc emitPosition*(c: NativeCollabClient; tick: uint64; file: string; line: int;
                   functionName = ""): bool =
  c.emitOp("position", %*{
    "tick": int64(tick),
    "rrTicks": int64(tick),
    "file": file,
    "line": line,
    "frameId": 0,
    "function": functionName
  })

proc emitBreakpoint*(c: NativeCollabClient; file: string; line: int; present: bool;
                     condition = ""): bool =
  if present:
    c.emitOp("breakpoint_set", %*{
      "file": file, "line": line, "enabled": true, "condition": condition
    })
  else:
    c.emitOp("breakpoint_remove", %*{
      "file": file, "line": line
    })

proc emitTracepoint*(c: NativeCollabClient; file: string; line: int; present: bool): bool =
  c.emitOp(if present: "tracepoint_set" else: "tracepoint_remove", %*{
    "file": file, "line": line
  })

proc emitWatch*(c: NativeCollabClient; expression: string; present: bool): bool =
  c.emitOp(if present: "watch_add" else: "watch_remove", %*{
    "expression": expression
  })

proc setFollowing*(c: NativeCollabClient; follow: bool) =
  if c.isNil:
    return
  if c.following == follow:
    return
  c.following = follow
  c.statusDirty = true
  if c.connected:
    discard c.sendJson(%*{
      "type": "awareness",
      "clientId": c.clientId,
      "surface": c.surface,
      "following": c.following
    })

proc statusText*(c: NativeCollabClient): string =
  if c.isNil:
    return ""
  if not c.connected:
    if c.lastError.len > 0:
      return "Collab: disconnected (" & c.lastError & ")"
    return ""
  var surfaces: seq[string] = @[]
  for p in c.participants:
    let lbl = surfaceDisplayLabel(p.surface)
    if lbl notin surfaces:
      surfaces.add lbl
  let peerCount = max(1, c.participants.len)
  let surfaceList = if surfaces.len > 0: " [" & surfaces.join(", ") & "]" else: ""
  let mode = if c.following: "Following" else: "Local"
  "Collab: " & $peerCount & " " & (if peerCount == 1: "peer" else: "peers") &
    surfaceList & " · " & mode

proc statusJson*(c: NativeCollabClient): JsonNode =
  if c.isNil:
    return %*{"connected": false, "roomId": "", "participants": [], "following": true, "summary": ""}
  var peers = newJArray()
  for p in c.participants:
    peers.add %*{
      "clientId": p.clientId,
      "displayName": p.displayName,
      "surface": p.surface,
      "label": surfaceDisplayLabel(p.surface),
      "role": p.role,
      "following": p.following
    }
  var posNode = newJNull()
  if c.latestSharedPosition.isSome:
    let pos = c.latestSharedPosition.get
    posNode = %*{
      "tick": int64(pos.tick),
      "rrTicks": int64(pos.rrTicks),
      "file": pos.file,
      "line": pos.line,
      "function": pos.functionName
    }
  %*{
    "connected": c.connected,
    "roomId": c.roomId,
    "wsUrl": c.wsUrl,
    "joinUrl": c.joinUrl,
    "clientId": c.clientId,
    "surface": c.surface,
    "displayName": c.displayName,
    "following": c.following,
    "revision": c.revision,
    "participants": peers,
    "latestSharedPosition": posNode,
    "summary": c.statusText(),
    "error": c.lastError
  }
