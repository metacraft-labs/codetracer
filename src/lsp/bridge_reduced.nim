## Leaner Nim version of the LSP bridge with fewer dedicated JS bindings.
## Compile with: nim js -d:nodejs bridge_reduced.nim

import std/jsffi
import std/asyncjs
import ../common/tool_lookup_node

proc requireModule(name: cstring): JsObject {.importjs: "__bridgeRequire(#)".}
proc field(target: JsObject; name: cstring): JsObject {.importjs: "#[#]".}
proc setField(target: JsObject; name: cstring; value: JsObject) {.importjs: "#[#] = #".}
proc newObject(): JsObject {.importjs: "({})".}
proc call0(fn: JsObject): JsObject {.importjs: "#()".}
proc call1(fn: JsObject; arg: JsObject): JsObject {.importjs: "#(#)".}
proc construct1(ctor: JsObject; arg: JsObject): JsObject {.importjs: "new #(#)".}
proc toJs(str: cstring): JsObject {.importjs: "#".}
proc spawnDefault(child: JsObject; cmd: cstring): JsObject {.importjs: "#.spawn(#, [], {stdio: ['pipe', 'pipe', 'pipe']})".}
proc spawnDefaultCwd(child: JsObject; cmd, cwd: cstring): JsObject {.importjs: "#.spawn(#, [], {stdio: ['pipe', 'pipe', 'pipe'], cwd: #})".}
proc spawnNoArgs(child: JsObject; cmd: cstring): JsObject {.importjs: "#.spawn(#, [], {stdio: ['pipe', 'pipe', 'pipe']})".}
proc spawnNoArgsCwd(child: JsObject; cmd, cwd: cstring): JsObject {.importjs: "#.spawn(#, [], {stdio: ['pipe', 'pipe', 'pipe'], cwd: #})".}
proc onEvent(target: JsObject; event: cstring; handler: proc (arg: JsObject) {.closure.}) {.importjs: "#.on(#, #)".}
proc onExit(target: JsObject; handler: proc (code, signal: JsObject) {.closure.}) {.importjs: "#.on('exit', #)".}
proc onClose(target: JsObject; handler: proc () {.closure.}) {.importjs: "#.on('close', #)".}
proc terminate(ws: JsObject) {.importjs: "#.terminate()".}
proc kill(child: JsObject) {.importjs: "#.kill()".}
proc isKilled(child: JsObject): bool {.importjs: "#.killed".}
proc toUtf8String(buf: JsObject): JsObject {.importjs: "#.toString('utf8')".}
proc readerListen(reader: JsObject; handler: proc(message: JsObject) {.closure.}) {.importjs: "#.listen(#)".}
proc logError(msg: JsObject) {.importjs: "console.error(#)".}
proc logWarn2(msg: JsObject; detail: JsObject) {.importjs: "console.warn(#, #)".}
proc logInfo(msg: JsObject) {.importjs: "console.log(#)".}
proc listenWithCallback(server: JsObject; port: cint; cb: proc () {.closure.}) {.importjs: "#.listen(#, #)".}
proc listenAsync(server: JsObject; port: cint): Future[void] {.async.} =
  await newPromise(proc (resolve: proc () {.closure.}) {.closure.} =
    listenWithCallback(server, port, resolve)
  )
proc serverAddressPort(server: JsObject): cint {.importjs: "#.address().port".}
proc createConnection(server: JsObject; reader, writer: JsObject; disposer: proc () {.closure.}): JsObject {.importjs: "#.createConnection(#, #, #)".}
proc forwardConnections(server: JsObject; a, b: JsObject) {.importjs: "#.forward(#, #)".}
proc unusedOnNotification(connection: JsObject; handler: proc(methodName, params: JsObject) {.closure.}): JsObject {.importjs: "#.onNotification(#)".}

type
  LspNotificationHandler* = proc(methodName, params: JsObject) {.closure.}

var
  notificationHandlers*: seq[LspNotificationHandler] = @[]
  languageServerMayStart*: proc(command, cwd: string):
      Future[tuple[may: bool, cwd: string]] = nil
    ## Asked before each language server starts, when set: a server starts
    ## only when `may`, and in the `cwd` answered, the folder that was judged
    ## (workspace trust, Workspace-Trust.md §2.1).
  languageServerStarted*: proc(stop: proc()): proc() = nil
    ## Told how to end each server that started, when set; what it returns is
    ## called when that server's connection closes.

proc registerLspNotificationHandler*(handler: LspNotificationHandler) = discard
proc clearLspNotificationHandlers* = discard
proc dispatchNotification(methodName, params: JsObject) = discard

const
  defaultRustAnalyzerCmd = "rust-analyzer"

proc startBridge*(port: cint = 3000; pathName: string = "/lsp"; lsCommand: string = ""; lsCwd: string = ""): Future[JsObject] {.async, exportc.} =
  let http = require("http")
  let wsModule = require("ws")
  let childProcess = require("child_process")
  let rpc = require("vscode-ws-jsonrpc")
  let rpcServer = require("vscode-ws-jsonrpc/server")
  let rpcStreams = require("vscode-jsonrpc/node.js")

  let server = call0(field(http, "createServer"))
  let commandToRun = programToStart(
    if lsCommand.len == 0: defaultRustAnalyzerCmd else: lsCommand)
  let commandCwd = lsCwd
  logInfo(toJs(("Spawning language server: " & commandToRun).cstring))
  let options = newObject()
  setField(options, "server", server)
  setField(options, "path", toJs(pathName.cstring))
  let wss = construct1(field(wsModule, "WebSocketServer"), options)

  onEvent(wss, "connection", proc (wsConn: JsObject) {.closure.} =
    # The reader is made at once, before the trust question below: it keeps
    # what the editor sends meanwhile (its `initialize` first) until the
    # connection listens, instead of losing it.
    let socket = call1(field(rpc, "toSocket"), wsConn)
    let reader = construct1(field(rpc, "WebSocketMessageReader"), socket)
    let writer = construct1(field(rpc, "WebSocketMessageWriter"), socket)
    proc serve(commandCwd = commandCwd) =

      let ls =
        if lsCommand.len == 0:
          if commandCwd.len == 0:
            spawnDefault(childProcess, commandToRun.cstring)
          else:
            spawnDefaultCwd(childProcess, commandToRun.cstring, commandCwd.cstring)
        else:
          if commandCwd.len == 0:
            spawnNoArgs(childProcess, commandToRun.cstring)
          else:
            spawnNoArgsCwd(childProcess, commandToRun.cstring, commandCwd.cstring)
      # onEvent(field(ls, "stdout"), "data", proc (chunk: JsObject) {.closure.} =
      #   logInfo(toUtf8String(chunk))
      # )
      # onEvent(field(ls, "stderr"), "data", proc (chunk: JsObject) {.closure.} =
      #   logError(toUtf8String(chunk))
      # )
      # onExit(ls, proc (codeObj: JsObject; signalObj: JsObject) {.closure.} =
      #   logWarn2(toJs("Language server exited with code"), codeObj)
      #   logWarn2(toJs("Language server exit signal"), signalObj)
      # )
      let lsReader = construct1(field(rpcStreams, "StreamMessageReader"), field(ls, "stdout"))
      let lsWriter = construct1(field(rpcStreams, "StreamMessageWriter"), field(ls, "stdin"))

      let clientConnection = createConnection(rpcServer, reader, writer, proc () {.closure.} =
        terminate(wsConn)
      )
      let serverConnection = createConnection(rpcServer, lsReader, lsWriter, proc () {.closure.} =
        if not isKilled(ls):
          kill(ls)
      )

      forwardConnections(rpcServer, clientConnection, serverConnection)

      var ended: proc() = nil
      onClose(wsConn, proc () {.closure.} =
        if not isKilled(ls):
          kill(ls)
        if not ended.isNil: ended()
      )
      if not languageServerStarted.isNil:
        ended = languageServerStarted(proc() =
          if not isKilled(ls):
            kill(ls)
          terminate(wsConn))
    if languageServerMayStart.isNil:
      serve()
    else:
      # Asked at each connection, right before the start: nothing is awaited
      # between the answer and the spawn.
      proc gated() {.async.} =
        var may = false
        var cwd = commandCwd
        try:
          (may, cwd) = await languageServerMayStart(commandToRun, commandCwd)
        except:
          may = false  # a question that failed starts nothing
        # The connection may have closed while the question was open: then
        # nothing starts, since nothing would end it.
        if may and field(wsConn, "readyState").to(int) == 1: serve(cwd)
        else: terminate(wsConn)
      discard gated()
  )

  await listenAsync(server, port)
  let actualPort = serverAddressPort(server)
  echo "LSP bridge listening on ws://localhost:" & $actualPort & pathName

  let result = newObject()
  setField(result, "server", server)
  setField(result, "wss", wss)
  setField(result, "port", toJs(($actualPort).cstring))
  return result
