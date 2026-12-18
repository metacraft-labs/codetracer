## viewmodel/host/native_lsp_gutter_client.nim — Non-blocking stdio LSP JSON-RPC
## client feeding `LspGutterService` from a background reader thread
## (CTFEAT-M5 / GS-AREQ1, GS-AREQ2, GS-AREQ3).
##
## Speaks standard LSP 3.17 Content-Length framed JSON-RPC over a child
## language server's stdin/stdout pipes:
## - Background reader thread reads framed JSON messages and pushes parsed
##   `textDocument/publishDiagnostics`, `textDocument/codeAction` responses,
##   and process-exit/crash events into a lock-free `Channel`.
## - UI thread calls `drainInto(lspSvc)` in < 0.1 ms without ever blocking on
##   pipes or subprocesses.
## - Supports `$/cancelRequest` for generation-stamped cancellation when edits
##   supersede in-flight code-action or diagnostic requests.
##
## Native (C) backend only.

when defined(js):
  {.error: "native_lsp_gutter_client.nim is native-only".}

import std/[json, osproc, streams, strutils, tables]
when defined(posix):
  import std/posix

import ../viewmodels/lsp_gutter_service

type
  LspServerCapabilities* = object
    hasCodeAction*: bool
    hasFoldingRange*: bool
    hasDiagnostic*: bool

  LspEventKind* = enum
    lekInitialized
    lekDiagnostics
    lekCodeActions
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

  LspReaderArgs = object
    outStream: Stream
    events: ptr Channel[LspIncomingEvent]
    wakeWrite: cint

  PendingCodeAction = object
    uri: string
    documentVersion: uint64
    line1: int

  NativeLspGutterClient* = ref object
    process: Process
    inStream: Stream
    events: ptr Channel[LspIncomingEvent]
    readerThread: Thread[LspReaderArgs]
    running*: bool
    initialized*: bool
    capabilities*: LspServerCapabilities
    nextRpcId: int64
    pendingActions: Table[int64, PendingCodeAction]
    pendingRpcByGutterReq: Table[uint64, int64]

var detachedLspClients: seq[NativeLspGutterClient]

proc readLspFrame(s: Stream; payload: var string): bool =
  ## Read one `Content-Length: N\r\n\r\n<N bytes>` LSP JSON-RPC frame.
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

proc readerLoop(args: LspReaderArgs) {.thread.} =
  var payload = ""
  while readLspFrame(args.outStream, payload):
    if payload.len == 0: continue
    try:
      let msg = parseJson(payload)
      if msg.kind != JObject: continue
      let meth = msg.getOrDefault("method").getStr("")
      if meth == "textDocument/publishDiagnostics":
        let params = msg.getOrDefault("params")
        if not params.isNil and params.kind == JObject:
          let uri = params.getOrDefault("uri").getStr("")
          let ver = uint64(max(0, params.getOrDefault("version").getBiggestInt(0)))
          let diags = parseLspDiagnostics(params.getOrDefault("diagnostics"))
          args.events[].send(LspIncomingEvent(
            kind: lekDiagnostics,
            uri: uri,
            documentVersion: ver,
            diagnostics: diags
          ))
      elif msg.hasKey("id"):
        let idVal = uint64(max(0, msg["id"].getBiggestInt(0)))
        let res = msg.getOrDefault("result")
        if not res.isNil and res.kind == JObject and res.hasKey("capabilities"):
          let capsNode = res.getOrDefault("capabilities")
          proc capEnabled(obj: JsonNode; key: string): bool =
            if obj.isNil or obj.kind != JObject: return false
            let n = obj.getOrDefault(key)
            if n.isNil: return false
            case n.kind
            of JBool: n.getBool(false)
            of JObject: true
            else: false
          args.events[].send(LspIncomingEvent(
            kind: lekInitialized,
            requestId: idVal,
            capabilities: LspServerCapabilities(
              hasCodeAction: capEnabled(capsNode, "codeActionProvider"),
              hasFoldingRange: capEnabled(capsNode, "foldingRangeProvider"),
              hasDiagnostic: capEnabled(capsNode, "diagnosticProvider")
            )
          ))
        elif not res.isNil and res.kind == JArray:
          args.events[].send(LspIncomingEvent(
            kind: lekCodeActions,
            requestId: idVal,
            actions: parseLspCodeActions(res, 0)
          ))
        elif not res.isNil and res.kind == JNull:
          args.events[].send(LspIncomingEvent(
            kind: lekCodeActions,
            requestId: idVal,
            actions: @[]
          ))
      when defined(posix):
        if args.wakeWrite >= 0:
          var b = 'l'
          discard posix.write(args.wakeWrite, addr b, 1)
    except CatchableError:
      discard
  # Pipe closed: language server exited or crashed.
  args.events[].send(LspIncomingEvent(
    kind: lekServerCrashed,
    errorMessage: "LSP server stdout closed"
  ))
  when defined(posix):
    if args.wakeWrite >= 0:
      var b = 'l'
      discard posix.write(args.wakeWrite, addr b, 1)

proc sendJsonRpc*(c: NativeLspGutterClient; msg: JsonNode): bool =
  if c.isNil or not c.running or c.inStream.isNil: return false
  try:
    let body = $msg
    let header = "Content-Length: " & $body.len & "\r\n\r\n"
    c.inStream.write(header)
    c.inStream.write(body)
    c.inStream.flush()
    true
  except CatchableError:
    c.running = false
    false

proc startNativeLspGutterClient*(command: string; args: openArray[string] = [];
                                 workingDir = "";
                                 wakeWrite: cint = -1): NativeLspGutterClient =
  ## Spawn a real stdio LSP server process and attach a non-blocking reader
  ## thread. Sends `initialize` asynchronously without waiting for the reply.
  let procObj = startProcess(command, workingDir = workingDir,
                             args = args, options = {poUsePath})
  let evChan = cast[ptr Channel[LspIncomingEvent]](allocShared0(sizeof(Channel[LspIncomingEvent])))
  evChan[].open()
  result = NativeLspGutterClient(
    process: procObj,
    inStream: procObj.inputStream,
    events: evChan,
    running: true,
    nextRpcId: 1,
    pendingActions: initTable[int64, PendingCodeAction](),
    pendingRpcByGutterReq: initTable[uint64, int64]()
  )
  createThread(result.readerThread, readerLoop, LspReaderArgs(
    outStream: procObj.outputStream,
    events: evChan,
    wakeWrite: wakeWrite
  ))
  let initId = result.nextRpcId
  inc result.nextRpcId
  let rootUriNode =
    if workingDir.len > 0: %("file://" & workingDir)
    else: newJNull()
  discard result.sendJsonRpc(%*{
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
  })

proc sendDidOpen*(c: NativeLspGutterClient; uri, languageId: string;
                  version: uint64; text: string) =
  discard c.sendJsonRpc(%*{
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
  discard c.sendJsonRpc(%*{
    "jsonrpc": "2.0",
    "method": "textDocument/didChange",
    "params": {
      "textDocument": {
        "uri": uri,
        "version": int64(version)
      },
      "contentChanges": [{"text": text}]
    }
  })

proc sendCodeActionRequest*(c: NativeLspGutterClient; gutterReqId: uint64;
                            uri: string; version: uint64; line1: int;
                            diags: openArray[LspDiagnosticItem]) =
  ## Send an asynchronous `textDocument/codeAction` request only if the server
  ## advertised `codeActionProvider` in `initializeResult.capabilities`.
  ## Prevents permanent stalls against servers (e.g. nimlangserver 1.12.0) that
  ## hang on unsupported methods.
  if c.isNil or not c.running: return
  if not c.initialized or not c.capabilities.hasCodeAction: return
  let rpcId = c.nextRpcId
  inc c.nextRpcId
  c.pendingActions[rpcId] = PendingCodeAction(
    uri: uri,
    documentVersion: version,
    line1: line1
  )
  c.pendingRpcByGutterReq[gutterReqId] = rpcId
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
  discard c.sendJsonRpc(%*{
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
  })

proc sendCancelRequest*(c: NativeLspGutterClient; gutterReqId: uint64) =
  if c.isNil or not c.running: return
  if c.pendingRpcByGutterReq.hasKey(gutterReqId):
    let rpcId = c.pendingRpcByGutterReq[gutterReqId]
    c.pendingRpcByGutterReq.del(gutterReqId)
    discard c.sendJsonRpc(%*{
      "jsonrpc": "2.0",
      "method": "$/cancelRequest",
      "params": {"id": rpcId}
    })

proc makeLspGutterProvider*(c: NativeLspGutterClient): LspGutterProvider =
  let client = c
  LspGutterProvider(
    requestCodeActions: proc(req: LspCodeActionRequest; onDone: LspCodeActionCallback) =
      if false and not onDone.isNil: discard
      client.sendCodeActionRequest(req.requestId, req.uri, req.documentVersion,
                                   req.line1, req.diagnostics),
    cancelRequest: proc(reqId: uint64) =
      client.sendCancelRequest(reqId)
  )

proc drainInto*(c: NativeLspGutterClient; svc: LspGutterService): int =
  ## Non-blocking drain of arrived LSP events into `svc`. O(events), never blocks.
  if c.isNil or c.events.isNil: return 0
  while true:
    let (got, ev) = c.events[].tryRecv()
    if not got: break
    inc result
    case ev.kind
    of lekInitialized:
      c.initialized = true
      c.capabilities = ev.capabilities
      discard c.sendJsonRpc(%*{
        "jsonrpc": "2.0",
        "method": "initialized",
        "params": {}
      })
      if not svc.isNil and svc.serverStatus in {lssIdle, lssStarting}:
        svc.serverStatus = lssReady
    of lekDiagnostics:
      if not svc.isNil:
        discard svc.applyPublishedDiagnostics(ev.uri, ev.documentVersion, ev.diagnostics)
    of lekCodeActions:
      let rpcId = int64(ev.requestId)
      if c.pendingActions.hasKey(rpcId):
        let meta = c.pendingActions[rpcId]
        c.pendingActions.del(rpcId)
        var fixedActions = ev.actions
        for a in fixedActions.mitems:
          a.line1 = meta.line1
        if not svc.isNil:
          discard svc.applyCodeActions(meta.uri, meta.documentVersion,
                                       meta.line1, fixedActions)
    of lekServerCrashed:
      c.running = false
      if not svc.isNil:
        svc.onServerCrashed(ev.errorMessage)

proc stop*(c: NativeLspGutterClient) =
  ## Terminate the language server cleanly without hanging on unresponsive pipes.
  if c.isNil: return
  c.running = false
  if not c.process.isNil:
    try:
      c.process.terminate()
    except CatchableError:
      discard
    try:
      c.process.close()
    except CatchableError:
      discard
    c.process = nil
  detachedLspClients.add c
