## viewmodel/host/native_lsp_gutter_client.nim — Non-blocking stdio LSP JSON-RPC
## client feeding `LspGutterService` (CTFEAT-M5 / GS-AREQ1, GS-AREQ2, GS-AREQ3).
##
## Speaks standard LSP 3.17 Content-Length framed JSON-RPC over a child
## language server's stdin/stdout pipes, with THREE background threads so the
## UI thread never touches a pipe that can block:
## - the READER parses frames from the server's stdout (at most
##   `MaxLspFrameBytes` each) into `LspIncomingEvent`s on a `Channel`;
## - the WRITER writes frames to the server's stdin. A server that stops
##   reading blocks only this thread: the UI thread hands it at most
##   `WriterWindow` frames at a time and keeps the rest in a bounded local
##   queue where a newer `didChange` of a document REPLACES the waiting one
##   (full-text sync, so the newest text is all the server needs) and a
##   request that does not fit is refused at once (`LspCodeActionReply.ok =
##   false`) instead of waiting;
## - the STDERR DRAIN reads and discards the server's stderr, so a chatty
##   server cannot fill that pipe and block itself.
##
## `drainInto(lspSvc)` runs on the UI thread in O(events) and never blocks.
## Every request's bookkeeping is removed when it is answered, fails, or is
## cancelled, so nothing grows without bound. `stop()` kills the server and
## never waits for it: the threads end when the pipes close and are joined
## then (`reapDetachedLspClients`), and the server's exit is collected once it
## has one, so a stopped client is reclaimed and a restarted server leaves no
## zombie. A broken pipe's SIGPIPE is blocked in the writer thread alone; the
## rest of the process and every child it spawns keep the default.
##
## Native (C) backend only.

when defined(js):
  {.error: "native_lsp_gutter_client.nim is native-only".}

import std/[atomics, json, os, osproc, streams, strutils, tables]
when defined(posix):
  import std/posix

import ../viewmodels/lsp_gutter_service

const
  MaxLspFrameBytes* = 64 * 1024 * 1024
    ## A frame announcing more than this is a protocol error: the client stops
    ## reading (the server is treated as crashed) instead of allocating it.
  WriterWindow* = 4
    ## Frames handed to the writer thread and not yet written. Beyond it,
    ## frames wait in the client's own queue on the UI thread.
  MaxQueuedFrames* = 256
    ## Frames that may wait in that queue. A request beyond it is refused.

type
  LspServerCapabilities* = object
    hasCodeAction*: bool
    hasFoldingRange*: bool
    hasDiagnostic*: bool

  LspEventKind* = enum
    lekInitialized
    lekDiagnostics
    lekCodeActions
    lekRpcError
    lekServerCrashed

  LspIncomingEvent* = object
    kind*: LspEventKind
    requestId*: uint64
    uri*: string
    documentVersion*: uint64
    line1*: int
    diagnostics*: seq[LspDiagnosticItem]
    actions*: seq[LspCodeActionItem]
    capabilities*: LspServerCapabilities
    errorMessage*: string

  WriterJob = object
    stop: bool
    frame: string

  LspShared = object
    events: Channel[LspIncomingEvent]
    writes: Channel[WriterJob]
    written: Atomic[int]
      ## Frames the writer finished (written or failed).
    wakeWrite: Atomic[cint]
    readerDone: Atomic[bool]
    writerDone: Atomic[bool]
    stderrDone: Atomic[bool]

  LspReaderArgs = object
    outStream: Stream
    shared: ptr LspShared

  LspWriterArgs = object
    inStream: Stream
    shared: ptr LspShared

  LspStderrArgs = object
    errStream: Stream
    shared: ptr LspShared

  QueuedFrame = object
    frame: string
    didChangeUri: string
      ## Non-empty for a `didChange`: a newer one for the same URI replaces it.
    rpcId: int64
      ## Non-zero for a request.

  PendingCodeAction = object
    gutterReqId: uint64
    uri: string
    documentVersion: uint64
    line1: int
    onDone: LspCodeActionCallback

  NativeLspGutterClient* = ref object
    process: Process
    shared: ptr LspShared
    readerThread: Thread[LspReaderArgs]
    writerThread: Thread[LspWriterArgs]
    stderrThread: Thread[LspStderrArgs]
    running*: bool
    initialized*: bool
    capabilities*: LspServerCapabilities
    nextRpcId: int64
    sentFrames: int
      ## Frames handed to the writer thread.
    queued: seq[QueuedFrame]
      ## Frames waiting for room in the writer's window (UI thread only).
    pendingActions: Table[int64, PendingCodeAction]
    rpcByGutterReq: Table[uint64, int64]
    refusedRequests*: int
      ## Requests refused because the queue was full (a server not reading).
    replacedDidChanges*: int
      ## `didChange`s superseded in the queue before reaching the server.

var detachedLspClients: seq[NativeLspGutterClient]
  ## Stopped clients whose threads had not finished yet.

proc wake(shared: ptr LspShared) =
  when defined(posix):
    let fd = shared.wakeWrite.load()
    if fd >= 0:
      var b = 'l'
      discard posix.write(fd, addr b, 1)

proc readLspFrame(s: Stream; payload: var string): bool =
  ## Read one `Content-Length: N\r\n\r\n<N bytes>` LSP JSON-RPC frame. False at
  ## end of stream, on a malformed header, or on a frame over the size cap.
  var contentLen = -1
  var line = ""
  while true:
    if not s.readLine(line):
      return false
    let trimmed = line.strip(chars = {'\r', '\n', ' ', '\t'})
    if trimmed.len == 0:
      if contentLen >= 0:
        break
      else:
        continue
    let lower = trimmed.toLowerAscii
    if lower.startsWith("content-length:"):
      let numStr = trimmed["content-length:".len .. ^1].strip()
      try:
        contentLen = parseInt(numStr)
      except ValueError:
        return false
      if contentLen > MaxLspFrameBytes:
        return false
  if contentLen <= 0:
    payload = ""
    return true
  payload = newString(contentLen)
  var got = 0
  while got < contentLen:
    let n = s.readData(addr payload[got], contentLen - got)
    if n <= 0:
      return false
    got += n
  true

proc parseLspDiagnostics(arr: JsonNode): seq[LspDiagnosticItem] =
  if arr.isNil or arr.kind != JArray: return @[]
  for d in arr:
    if d.kind != JObject: continue
    let rng = d.getOrDefault("range")
    if rng.isNil or rng.kind != JObject: continue
    let st = rng.getOrDefault("start")
    let en = rng.getOrDefault("end")
    if st.isNil or st.kind != JObject: continue
    let line0 = st.getOrDefault("line").getInt(0)
    let col0 = st.getOrDefault("character").getInt(0)
    let endLine0 = if not en.isNil and en.kind == JObject: en.getOrDefault("line").getInt(line0) else: line0
    let endCol0 = if not en.isNil and en.kind == JObject: en.getOrDefault("character").getInt(col0 + 1) else: col0 + 1
    let sevInt = d.getOrDefault("severity").getInt(1)
    let sev = case sevInt
              of 1: ldsError
              of 2: ldsWarning
              of 3: ldsInformation
              else: ldsHint
    let msg = d.getOrDefault("message").getStr("")
    let src = d.getOrDefault("source").getStr("")
    let codeNode = d.getOrDefault("code")
    let code = if codeNode.isNil: ""
               elif codeNode.kind == JString: codeNode.getStr()
               else: $codeNode
    let dataNode = d.getOrDefault("data")
    let hasQf = not dataNode.isNil and dataNode.kind == JObject and
                dataNode.getOrDefault("hasQuickFix").getBool(false)
    result.add LspDiagnosticItem(
      line1: line0 + 1,
      col1: col0 + 1,
      endLine1: endLine0 + 1,
      endCol1: endCol0 + 1,
      severity: sev,
      message: msg,
      source: src,
      code: code,
      hasQuickFix: hasQf
    )

proc parseLspCodeActions(arr: JsonNode; line1: int): seq[LspCodeActionItem] =
  if arr.isNil or arr.kind != JArray: return @[]
  for item in arr:
    if item.kind != JObject: continue
    let title = item.getOrDefault("title").getStr("")
    if title.len == 0: continue
    let kind = item.getOrDefault("kind").getStr("quickfix")
    let pref = item.getOrDefault("isPreferred").getBool(false)
    let cmdNode = item.getOrDefault("command")
    let cmdId = if cmdNode.isNil: ""
                elif cmdNode.kind == JString: cmdNode.getStr("")
                elif cmdNode.kind == JObject: cmdNode.getOrDefault("command").getStr("")
                else: ""
    result.add LspCodeActionItem(
      title: title,
      kind: kind,
      line1: line1,
      isPreferred: pref,
      commandId: cmdId
    )

proc capEnabled(obj: JsonNode; key: string): bool =
  if obj.isNil or obj.kind != JObject: return false
  let n = obj.getOrDefault(key)
  if n.isNil: return false
  case n.kind
  of JBool: n.getBool(false)
  of JObject: true
  else: false

proc eventOf(msg: JsonNode; ev: var LspIncomingEvent): bool =
  ## The event a server message carries, if any.
  let meth = msg.getOrDefault("method").getStr("")
  if meth == "textDocument/publishDiagnostics":
    let params = msg.getOrDefault("params")
    if params.isNil or params.kind != JObject: return false
    ev = LspIncomingEvent(
      kind: lekDiagnostics,
      uri: params.getOrDefault("uri").getStr(""),
      documentVersion: uint64(max(0, params.getOrDefault("version").getBiggestInt(0))),
      diagnostics: parseLspDiagnostics(params.getOrDefault("diagnostics")))
    return true
  if meth.len > 0 or not msg.hasKey("id"):
    # A server-to-client request or notification the gutter has no use for.
    return false
  let idVal = uint64(max(0, msg["id"].getBiggestInt(0)))
  let err = msg.getOrDefault("error")
  if not err.isNil and err.kind == JObject:
    ev = LspIncomingEvent(kind: lekRpcError, requestId: idVal,
                          errorMessage: err.getOrDefault("message").getStr("error"))
    return true
  let res = msg.getOrDefault("result")
  if not res.isNil and res.kind == JObject and res.hasKey("capabilities"):
    let capsNode = res.getOrDefault("capabilities")
    ev = LspIncomingEvent(
      kind: lekInitialized,
      requestId: idVal,
      capabilities: LspServerCapabilities(
        hasCodeAction: capEnabled(capsNode, "codeActionProvider"),
        hasFoldingRange: capEnabled(capsNode, "foldingRangeProvider"),
        hasDiagnostic: capEnabled(capsNode, "diagnosticProvider")))
    return true
  if not res.isNil and res.kind == JArray:
    ev = LspIncomingEvent(kind: lekCodeActions, requestId: idVal,
                          actions: parseLspCodeActions(res, 0))
    return true
  # `null` (or a missing result): an empty answer.
  ev = LspIncomingEvent(kind: lekCodeActions, requestId: idVal)
  true

proc readerLoop(args: LspReaderArgs) {.thread.} =
  var payload = ""
  {.cast(gcsafe).}:
    while readLspFrame(args.outStream, payload):
      if payload.len == 0: continue
      try:
        let msg = parseJson(payload)
        if msg.kind != JObject: continue
        var ev: LspIncomingEvent
        if eventOf(msg, ev):
          args.shared.events.send(ev)
          args.shared.wake()
      except CatchableError:
        discard
  # Pipe closed (or a frame over the cap): the server is gone to us.
  args.shared.events.send(LspIncomingEvent(
    kind: lekServerCrashed,
    errorMessage: "LSP server stdout closed"
  ))
  args.shared.wake()
  args.shared.readerDone.store(true)

proc writerLoop(args: LspWriterArgs) {.thread.} =
  # A server that exits while this thread writes its stdin raises SIGPIPE at
  # THIS thread, which would kill the whole front-end. The signal is blocked
  # here only — not ignored process-wide, which every child the front-end
  # spawns (git, builds, the Shell pane's shell) would inherit — so the write
  # fails with EPIPE instead and the frames are dropped (the reader reports
  # the crash). A pending, blocked SIGPIPE dies with the thread.
  when defined(posix):
    var blocked, previous: Sigset
    discard sigemptyset(blocked)
    discard sigaddset(blocked, SIGPIPE)
    discard pthread_sigmask(SIG_BLOCK, blocked, previous)
  var broken = false
  while true:
    let job = args.shared.writes.recv()
    if job.stop:
      break
    if not broken:
      {.cast(gcsafe).}:
        try:
          args.inStream.write(job.frame)
          args.inStream.flush()
        except CatchableError:
          # The server closed its stdin (exited): later frames are dropped;
          # the reader reports the crash.
          broken = true
    args.shared.written.atomicInc()
  args.shared.writerDone.store(true)

proc stderrLoop(args: LspStderrArgs) {.thread.} =
  var buf = newString(4096)
  {.cast(gcsafe).}:
    try:
      while true:
        let n = args.errStream.readData(addr buf[0], buf.len)
        if n <= 0: break
    except CatchableError:
      discard
  args.shared.stderrDone.store(true)

proc frameOf(msg: JsonNode): string =
  let body = $msg
  "Content-Length: " & $body.len & "\r\n\r\n" & body

proc inWriter(c: NativeLspGutterClient): int =
  c.sentFrames - c.shared.written.load()

proc pump*(c: NativeLspGutterClient) =
  ## Move queued frames into the writer's window as it frees up. Never blocks.
  if c.isNil or c.shared.isNil or not c.running: return
  while c.queued.len > 0 and c.inWriter() < WriterWindow:
    let q = c.queued[0]
    c.queued.delete(0)
    c.shared.writes.send(WriterJob(frame: q.frame))
    inc c.sentFrames

proc enqueue(c: NativeLspGutterClient; msg: JsonNode; didChangeUri = "";
             rpcId = 0'i64): bool =
  ## Queue one frame for the server. A `didChange` replaces a waiting one for
  ## the same document; a request is refused (false) when the queue is full.
  if c.isNil or not c.running or c.shared.isNil: return false
  let frame = frameOf(msg)
  if didChangeUri.len > 0:
    for q in c.queued.mitems:
      if q.didChangeUri == didChangeUri:
        q.frame = frame
        inc c.replacedDidChanges
        c.pump()
        return true
  if c.queued.len >= MaxQueuedFrames:
    if rpcId != 0:
      inc c.refusedRequests
      return false
    # A notification past the bound: drop the oldest waiting didChange (a
    # newer one supersedes it anyway), else refuse.
    var dropped = false
    for i, q in c.queued:
      if q.didChangeUri.len > 0:
        c.queued.delete(i)
        dropped = true
        break
    if not dropped:
      return false
  c.queued.add QueuedFrame(frame: frame, didChangeUri: didChangeUri, rpcId: rpcId)
  c.pump()
  true

proc sendJsonRpc*(c: NativeLspGutterClient; msg: JsonNode): bool =
  ## Queue a message for the server; never blocks on its pipe.
  c.enqueue(msg)

proc serverPid*(c: NativeLspGutterClient): int =
  ## The language server's process id (-1 once the client let go of it).
  if c.isNil or c.process.isNil: -1 else: c.process.processID

proc framesWritten*(c: NativeLspGutterClient): int =
  ## Frames the writer thread has finished with (written, or dropped on a
  ## broken pipe).
  if c.isNil or c.shared.isNil: 0 else: c.shared.written.load()

proc queuedFrameCount*(c: NativeLspGutterClient): int =
  if c.isNil: 0 else: c.queued.len

proc pendingRequestCount*(c: NativeLspGutterClient): int =
  ## Code-action requests awaiting an answer (bounded: removed on reply,
  ## error and cancel).
  if c.isNil: 0 else: c.pendingActions.len

proc startNativeLspGutterClient*(command: string; args: openArray[string] = [];
                                 workingDir = "";
                                 wakeWrite: cint = -1): NativeLspGutterClient =
  ## Spawn a real stdio LSP server process and attach the reader, writer and
  ## stderr threads. Sends `initialize` without waiting for the reply.
  let procObj = startProcess(command, workingDir = workingDir,
                             args = args, options = {poUsePath})
  let shared = cast[ptr LspShared](allocShared0(sizeof(LspShared)))
  shared.events.open()
  shared.writes.open()
  shared.wakeWrite.store(wakeWrite)
  result = NativeLspGutterClient(
    process: procObj,
    shared: shared,
    running: true,
    nextRpcId: 1,
    pendingActions: initTable[int64, PendingCodeAction](),
    rpcByGutterReq: initTable[uint64, int64]()
  )
  createThread(result.readerThread, readerLoop, LspReaderArgs(
    outStream: procObj.outputStream, shared: shared))
  createThread(result.writerThread, writerLoop, LspWriterArgs(
    inStream: procObj.inputStream, shared: shared))
  createThread(result.stderrThread, stderrLoop, LspStderrArgs(
    errStream: procObj.errorStream, shared: shared))
  let initId = result.nextRpcId
  inc result.nextRpcId
  let rootUriNode =
    if workingDir.len > 0: %("file://" & workingDir)
    else: newJNull()
  discard result.enqueue(%*{
    "jsonrpc": "2.0",
    "id": initId,
    "method": "initialize",
    "params": {
      "processId": newJNull(),
      "rootUri": rootUriNode,
      "capabilities": {
        "textDocument": {
          "publishDiagnostics": {"versionSupport": true},
          "codeAction": {"codeActionLiteralSupport": {"codeActionKind": {"valueSet": ["quickfix", "refactor"]}}}
        }
      }
    }
  }, rpcId = initId)

proc sendDidOpen*(c: NativeLspGutterClient; uri, languageId: string;
                  version: uint64; text: string) =
  discard c.enqueue(%*{
    "jsonrpc": "2.0",
    "method": "textDocument/didOpen",
    "params": {
      "textDocument": {
        "uri": uri,
        "languageId": languageId,
        "version": int64(version),
        "text": text
      }
    }
  })

proc sendDidChange*(c: NativeLspGutterClient; uri: string;
                    version: uint64; text: string) =
  ## Full-text `didChange`; replaces one for `uri` still waiting to be written.
  discard c.enqueue(%*{
    "jsonrpc": "2.0",
    "method": "textDocument/didChange",
    "params": {
      "textDocument": {
        "uri": uri,
        "version": int64(version)
      },
      "contentChanges": [{"text": text}]
    }
  }, didChangeUri = uri)

proc sendDidClose*(c: NativeLspGutterClient; uri: string) =
  discard c.enqueue(%*{
    "jsonrpc": "2.0",
    "method": "textDocument/didClose",
    "params": {"textDocument": {"uri": uri}}
  })

proc forgetRequest(c: NativeLspGutterClient; rpcId: int64): PendingCodeAction =
  ## Remove every trace of request `rpcId`; answers what it was.
  if c.pendingActions.hasKey(rpcId):
    result = c.pendingActions[rpcId]
    c.pendingActions.del(rpcId)
    c.rpcByGutterReq.del(result.gutterReqId)

proc sendCodeActionRequest*(c: NativeLspGutterClient; gutterReqId: uint64;
                            uri: string; version: uint64; line1: int;
                            diags: openArray[LspDiagnosticItem];
                            onDone: LspCodeActionCallback = nil): bool =
  ## Send an asynchronous `textDocument/codeAction` request only if the server
  ## advertised `codeActionProvider` in `initializeResult.capabilities`
  ## (servers such as nimlangserver 1.12.0 hang on unsupported methods).
  ## False when not sent (unsupported, stopped, or the queue is full).
  if c.isNil or not c.running: return false
  if not c.initialized or not c.capabilities.hasCodeAction: return false
  let rpcId = c.nextRpcId
  inc c.nextRpcId
  var diagNodes = newJArray()
  for d in diags:
    diagNodes.add %*{
      "range": {
        "start": {"line": max(0, d.line1 - 1), "character": max(0, d.col1 - 1)},
        "end": {"line": max(0, d.endLine1 - 1), "character": max(0, d.endCol1 - 1)}
      },
      "severity": ord(d.severity),
      "message": d.message
    }
  let sent = c.enqueue(%*{
    "jsonrpc": "2.0",
    "id": rpcId,
    "method": "textDocument/codeAction",
    "params": {
      "textDocument": {"uri": uri},
      "range": {
        "start": {"line": max(0, line1 - 1), "character": 0},
        "end": {"line": max(0, line1 - 1), "character": 1000}
      },
      "context": {
        "diagnostics": diagNodes
      }
    }
  }, rpcId = rpcId)
  if not sent:
    return false
  c.pendingActions[rpcId] = PendingCodeAction(
    gutterReqId: gutterReqId,
    uri: uri,
    documentVersion: version,
    line1: line1,
    onDone: onDone
  )
  c.rpcByGutterReq[gutterReqId] = rpcId
  true

proc sendCancelRequest*(c: NativeLspGutterClient; gutterReqId: uint64) =
  ## `$/cancelRequest` for a gutter request still out; its bookkeeping goes.
  if c.isNil or not c.running: return
  if not c.rpcByGutterReq.hasKey(gutterReqId): return
  let rpcId = c.rpcByGutterReq[gutterReqId]
  discard c.forgetRequest(rpcId)
  # A request still waiting in the queue is simply not sent.
  for i, q in c.queued:
    if q.rpcId == rpcId:
      c.queued.delete(i)
      return
  discard c.enqueue(%*{
    "jsonrpc": "2.0",
    "method": "$/cancelRequest",
    "params": {"id": rpcId}
  })

proc makeLspGutterProvider*(c: NativeLspGutterClient): LspGutterProvider =
  ## Code actions and cancellation through this client. Answers come back
  ## through `drainInto` as `LspCodeActionReply`s carrying the gutter request
  ## id, so the service clears its active request; a request that cannot be
  ## sent is answered `ok = false` at once.
  let client = c
  LspGutterProvider(
    requestCodeActions: proc(req: LspCodeActionRequest; onDone: LspCodeActionCallback) =
      if client.isNil or not client.running or not client.initialized or
         not client.capabilities.hasCodeAction:
        return
      if not client.sendCodeActionRequest(req.requestId, req.uri,
                                          req.documentVersion, req.line1,
                                          req.diagnostics, onDone):
        if not onDone.isNil:
          onDone(LspCodeActionReply(requestId: req.requestId, uri: req.uri,
                                    documentVersion: req.documentVersion,
                                    line1: req.line1, ok: false,
                                    errorMessage: "language server busy")),
    cancelRequest: proc(reqId: uint64) =
      client.sendCancelRequest(reqId)
  )

proc drainRouted*(c: NativeLspGutterClient;
                  svcFor: proc(uri: string): LspGutterService {.closure.};
                  allSvcs: proc(): seq[LspGutterService] {.closure.};
                  nowMs: int64 = -1): int =
  ## Non-blocking drain of arrived LSP events for a server shared by several
  ## documents: diagnostics go to the service `svcFor(uri)` names, server-wide
  ## events (ready, crashed) to every service `allSvcs` lists. O(events),
  ## never blocks. `nowMs` is the UI clock, for the service's rule on
  ## diagnostics that carry no version (`applyPublishedDiagnostics`).
  if c.isNil or c.shared.isNil: return 0
  c.pump()
  while true:
    let (got, ev) = c.shared.events.tryRecv()
    if not got: break
    inc result
    case ev.kind
    of lekInitialized:
      c.initialized = true
      c.capabilities = ev.capabilities
      discard c.enqueue(%*{
        "jsonrpc": "2.0",
        "method": "initialized",
        "params": {}
      })
      if not allSvcs.isNil:
        for svc in allSvcs():
          if not svc.isNil and svc.serverStatus in {lssIdle, lssStarting}:
            svc.serverStatus = lssReady
    of lekDiagnostics:
      let svc = if svcFor.isNil: nil else: svcFor(ev.uri)
      if not svc.isNil:
        discard svc.applyPublishedDiagnostics(ev.uri, ev.documentVersion,
                                              ev.diagnostics, nowMs)
    of lekCodeActions, lekRpcError:
      let rpcId = int64(ev.requestId)
      if c.pendingActions.hasKey(rpcId):
        let meta = c.forgetRequest(rpcId)
        var fixedActions = ev.actions
        for a in fixedActions.mitems:
          a.line1 = meta.line1
        let reply = LspCodeActionReply(
          requestId: meta.gutterReqId,
          uri: meta.uri,
          documentVersion: meta.documentVersion,
          line1: meta.line1,
          ok: ev.kind == lekCodeActions,
          actions: fixedActions,
          errorMessage: ev.errorMessage)
        if not meta.onDone.isNil:
          meta.onDone(reply)
        else:
          let svc = if svcFor.isNil: nil else: svcFor(meta.uri)
          if not svc.isNil:
            discard svc.handleCodeActionReply(reply)
    of lekServerCrashed:
      c.running = false
      c.queued.setLen(0)
      c.pendingActions.clear()
      c.rpcByGutterReq.clear()
      if not allSvcs.isNil:
        for svc in allSvcs():
          if not svc.isNil:
            svc.onServerCrashed(ev.errorMessage)
  c.pump()

proc drainInto*(c: NativeLspGutterClient; svc: LspGutterService;
                nowMs: int64 = -1): int =
  ## `drainRouted` for a server serving the one document of `svc`.
  let one = svc
  proc svcFor(uri: string): LspGutterService = one
  proc allSvcs(): seq[LspGutterService] =
    if not one.isNil: result.add one
  c.drainRouted(svcFor, allSvcs, nowMs)

proc threadsDone(c: NativeLspGutterClient): bool =
  c.shared.readerDone.load() and c.shared.writerDone.load() and
    c.shared.stderrDone.load()

var unreapedServers: seq[Process]
  ## Killed servers whose exit has not been collected yet (`reapServers`).

proc reapServers() =
  ## Collect the exit of every killed server that has exited (`waitpid`
  ## with WNOHANG, through `peekExitCode`), so none stays a zombie; one still
  ## running is tried again on the next call. Never blocks.
  var kept: seq[Process] = @[]
  for p in unreapedServers:
    var exited = true
    try:
      exited = p.peekExitCode() != -1
    except CatchableError:
      exited = true
    if exited:
      try: p.close()
      except CatchableError: discard
    else:
      kept.add p
  unreapedServers = kept

proc unreapedServerCount*(): int =
  ## Killed servers still waiting to be reaped (headless verification).
  reapServers()
  unreapedServers.len

proc reclaim(c: NativeLspGutterClient) =
  joinThread(c.readerThread)
  joinThread(c.writerThread)
  joinThread(c.stderrThread)
  if not c.process.isNil:
    unreapedServers.add c.process
    c.process = nil
    reapServers()
  c.shared.events.close()
  c.shared.writes.close()
  deallocShared(c.shared)
  c.shared = nil

proc reapDetachedLspClients*(): int =
  ## Join and free every stopped client whose threads have finished, and reap
  ## killed servers that have exited. Never blocks; answers how many clients
  ## were reclaimed.
  reapServers()
  var kept: seq[NativeLspGutterClient] = @[]
  for c in detachedLspClients:
    if not c.shared.isNil and c.threadsDone():
      c.reclaim()
      inc result
    else:
      kept.add c
  detachedLspClients = kept

proc detachedLspClientCount*(): int = detachedLspClients.len

proc stop*(c: NativeLspGutterClient) =
  ## Kill the language server without waiting for it. The client's threads end
  ## as its pipes close; they are joined here if that already happened, or by
  ## a later `reapDetachedLspClients` (any later `stop` reaps too).
  if c.isNil or c.shared.isNil: return
  c.running = false
  c.queued.setLen(0)
  c.pendingActions.clear()
  c.rpcByGutterReq.clear()
  c.shared.wakeWrite.store(-1)
  c.shared.writes.send(WriterJob(stop: true))
  if not c.process.isNil:
    try:
      c.process.kill()
    except CatchableError:
      discard
  # The pipes close within moments of the kill; give them a brief chance so
  # the common case is reclaimed at once, but never wait on a stuck server.
  for _ in 0 ..< 10:
    if c.threadsDone(): break
    sleep(2)
  if c.threadsDone():
    c.reclaim()
  else:
    detachedLspClients.add c
  discard reapDetachedLspClients()
