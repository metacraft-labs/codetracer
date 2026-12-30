## entries/vscode_host.nim — the VS Code extension host's side of CodeTracer.
##
## Shared-DOM-Front-Ends D2 and D5: the extension host owns one primary
## `DebuggerSession` per CodeTracer debug session, and every webview panel
## mirrors the ACTIVE one (`entries/vscode_panel`) over `postMessage`. One
## stop is loaded once, not once per webview, and every panel shows the same
## revision of the session (SDF-AREQ8: several sessions may be active; VS
## Code's own debug toolbar and session picker switch between them, and the
## extension tells the host which one is active).
##
## THE HOST NEVER LAUNCHES THE REPLAY. VS Code's debug adapter does, through
## its own `launch` request; the host's session is a second client of that
## replay, attaching on the first stop it reports and taking every later move
## from the replay's events (`DebuggerSession.followBackendMoves`), as the
## `ct host` server's does (`sync/hosted_primary`). Its requests go through
## the debug session's `customRequest`; the replay's events reach it from the
## extension's `DebugAdapterTracker`.
##
## The extension (TypeScript) calls the functions exported at the end of this
## module. TypeScript keeps only VS Code integration: panel lifecycle, the
## debug adapter, and the editor decorations VS Code draws itself, which are
## fed from here (`ctHostOnFlowLines`).
##
## Compiled with `nim js -d:nodejs` to `vscode_host.js`.

when not defined(js):
  {.error: "entries/vscode_host runs in the VS Code extension host (JS).".}
when defined(ctWeb):
  {.error: "entries/vscode_host runs in the VS Code extension host, a Node " &
    "context that reads files with `fs`; a web build has no extension host.".}

import std/[asyncjs, json, jsffi, options, strutils, tables]
from std/os import parentDir

import isonim/core/[signals, computation, owner, async_compat]
from isonim/core/batch import untrack

import ../viewmodel/backend/backend_service
import ../viewmodel/sdk/[debugger_session, trace_source, expression_eval]
import ../viewmodel/store/[replay_data_store, types]
import ../viewmodel/session_vm
import ../viewmodel/viewport
import ../viewmodel/sync/[sync_host, transport, webview_transport]
import ../viewmodel/viewmodels/[calltrace_vm, debug_controls_vm,
                                filesystem_vm, flow_vm, flow_line_values,
                                scratchpad_vm, state_vm, trace_log_vm]
import ../viewmodel/viewmodels/[origin_chain_vm, origin_chain_bridges]
import ../viewmodel/viewmodels/[low_level_code_vm, generated_code_presenter,
                                nim_tracing_vm]
from ../viewmodel/viewmodels/nim_c_producer import isGeneratedNimC, NimCTargetId
from ../viewmodel/store/stop_timeline import stopIdentityOf
from ../viewmodel/sdk/stop_loader import spLowLevelCode, reload
import ../../common/lang as common_lang

# A tracepoint row's detail when `ct/run-tracepoints` was refused — the one
# wording the terminal and GPUI also use (`tracepointRefusalText`), defined
# beside the request it answers.
export replay_data_store.TracepointRunRefused

type
  HostedDebugSession = ref object
    ## One VS Code debug session's primary.
    debugger: DebuggerSession
    handlers: seq[EventHandler]
      ## The backend's event handlers: the replay's events, delivered by the
      ## extension's tracker (`ctHostDeliverEvent`).
    tracepoints: seq[TracepointSweepSpec]
      ## The tracepoints run over the recording so far; each sweep's answer
      ## is applied for all of them (`applyTracepointResults`).
    sourceFiles: seq[string]
      ## The recording's source files, for the file tree once it exists.
    traceFolder: string
      ## The recording's folder: a Nim recording keeps its generated C in
      ## `<folder>/nimcache/`, which View Generated C Source lists.
    followingGeneratedC: bool
      ## The generated C listing follows this session's stops
      ## (`followStopWithGeneratedC`); `followDispose` ends that.
    followDispose: proc()

  VsCodeHost* = ref object
    sync: SyncHost
    sessions: Table[string, HostedDebugSession]
    active: Signal[string]
      ## The session the panels show; "" before VS Code names one.
    hosted: Signal[int]
      ## Bumped when a session starts being hosted, so effects that read
      ## the active session's ViewModels re-run.
    disposeRoot: proc()
    openFileListener: proc(path: string)
      ## Opens a file in VS Code's editor: the file tree's "open" (the source
      ## editor role is always the editor's, Shared-DOM-Front-Ends D9).
    lowLevelShown: bool
      ## A Low Level Code panel is open: every hosted session's stop loader
      ## asks for the listing of its stop (`LowLevelCodeVM.shown`).
    noticeListener: proc(message: string)
      ## Says what a Low Level Code gesture could not do (VS Code's
      ## notification): a generated C listing that could not be built.
    nimTrace: NimTracingVM
      ## The editor's Nim compile-time trace, in flight or settled; the
      ## extension runs nimsuggest (`ctHostNimTraceBegin` / `…Settle`).

proc stringify(o: JsObject): cstring {.importjs: "JSON.stringify(#)".}
proc jsParse(s: cstring): JsObject {.importjs: "JSON.parse(#)".}

proc jsonOf(o: JsObject): JsonNode =
  if o.isNil or jsTypeOf(o) == cstring"undefined": newJNull()
  else: parseJson($stringify(o))

proc jsOf(n: JsonNode): JsObject =
  jsParse(cstring($(if n.isNil: newJNull() else: n)))

proc callRequest(send: JsObject; command: cstring; args: JsObject;
                 done: proc(result: JsObject)) {.importjs: """
  (function(f, c, a, d) {
    Promise.resolve().then(function() { return f(c, a); })
      .then(function(r) { d(r === undefined ? null : r); },
            function() { d(null); });
  })(#, #, #, #)""".}
  ## `send(command, args)` — the debug session's `customRequest` — settled
  ## into `done`, with `null` for a refused or failed request: the replay's
  ## answer body, or nothing (`backend_service.responseSucceeded` reads a
  ## bare body and `null` exactly so).

proc newCustomRequestBackend(h: HostedDebugSession;
                             send: JsObject): BackendService =
  ## A `BackendService` over a VS Code debug session.
  proc request(command: string; args: JsonNode): BackendFuture[JsonNode] =
    let arguments = jsOf(if args.isNil: newJObject() else: args)
    newPromise(proc(resolve: proc(response: JsonNode)) =
      callRequest(send, cstring(command), arguments,
        proc(response: JsObject) = resolve(jsonOf(response))))
  proc onEvent(handler: EventHandler) =
    h.handlers.add(handler)
  proc disconnect() =
    h.handlers = @[]
  BackendService(sendProc: request, onEventProc: onEvent,
                 disconnectProc: disconnect)

proc sessionLanguage(file: string): string =
  ## A file's language as `ct/load-locals` names it.
  langWireName(common_lang.toLangFromFilename(file))

proc sourceFileTree*(paths: openArray[string]): FilesystemEntryNode =
  ## The file tree of a recording's sources: their folders nested by path,
  ## the files as leaves, under one root.
  result = FilesystemEntryNode(text: "source folders", isFolder: true,
                               isExpanded: true)
  for path in paths:
    let parts = path.split('/')
    var node = addr result
    var prefix = ""
    for i, part in parts:
      if part.len == 0:
        continue
      prefix &= "/" & part
      let isFile = i == parts.high
      var found = -1
      for j, child in node.children:
        if child.text == part and child.isFolder == not isFile:
          found = j
          break
      if found < 0:
        node.children.add FilesystemEntryNode(text: part, path: prefix,
                                              isFolder: not isFile)
        found = node.children.high
      node = addr node.children[found]

proc newVsCodeHost*(): VsCodeHost =
  let host = VsCodeHost(sync: newSyncHost(),
                        sessions: initTable[string, HostedDebugSession](),
                        nimTrace: newNimTracingVM())
  createRoot proc(dispose: proc()) =
    host.disposeRoot = dispose
    host.active = createSignal("")
    host.hosted = createSignal(0)
  host

proc activate*(host: VsCodeHost; id: string) =
  ## Make debug session `id` the one every panel shows.
  host.active.val = id
  if not host.sync.primary(id).isNil:
    host.sync.activate(id)

proc openSession*(host: VsCodeHost; id, traceFolder: string;
                  send: JsObject) =
  ## Host debug session `id`, recording `traceFolder`; `send` is its
  ## `customRequest`. The session is attached on the first stop the replay
  ## reports, and published to the panels then.
  if host.sessions.hasKey(id):
    return
  let hosted = HostedDebugSession(traceFolder: traceFolder)
  let backend = newCustomRequestBackend(hosted, send)
  let debugger = newDebuggerSession(backend)
  hosted.debugger = debugger
  debugger.store.sourceLanguageOf = sessionLanguage
  debugger.store.viewportScheduler = timeoutScheduler()
  host.sessions[id] = hosted
  let trace = localFolderTrace(traceFolder)
  let theHost = host
  backend.onEvent proc(event: JsonNode) =
    if debugger.phase.val != dspReady and not event.isNil and
       event.kind == JObject and
       event{"kind"}.getStr("") in CompleteMoveEventNames:
      debugger.store.applyCompleteMove(
        if event.hasKey("data"): event["data"] else: event)
      debugger.attach(trace)
      # The Origin Chain the State panel shows (Value-Origin §3.2): the
      # session's own, wired to its State pane and Scratchpad as the
      # desktop's is (`ui/state.createSessionOriginChainVM`), before the
      # session is published, so the panels mirror it.
      let session = debugger.session
      if session.originChainVM.isNil and not session.stateVM.isNil:
        let origin = createOriginChainVM(session.store)
        wireOriginChainBridges(session.stateVM, origin,
          proc(): ScratchpadVM = session.scratchpadVM)
        session.attachOriginChainVM(origin)
      # A session of several recordings (a `session.toml`): requests reach a
      # recording by the thread id they carry (`ct/listProcesses` names each
      # recording's), so a boundary chip whose counterpart is in another
      # recording moves the debugger there by routing its jump to that
      # recording's thread, and VS Code follows the stop into it.
      onComplete(debugger.backend.send("ct/listProcesses", newJObject()),
        proc(response: JsonNode) =
          if responseSucceeded(response):
            session.applyListProcessesResponse(response),
        proc(message: string) = discard)
      if not session.eventLogVM.isNil:
        session.eventLogVM.onSwitchProcessProc = proc(recordingId: string) =
          let entry = session.entryForRecording(recordingId)
          if entry.isSome and entry.get.routingThreadId != 0:
            var where = session.store.debugger.val
            where.threadId = uint32(entry.get.routingThreadId)
            session.store.debugger.val = where
          session.onSwitchProcess(recordingId)
      # The panels mark the call the debugger is in after every move, as on
      # the desktop.
      debugger.session.calltraceVM.followDebuggerCall()
      # The Request Panel role (Shared-DOM-Front-Ends Q8): the first poll
      # says how many requests the recording served (`recordedTotal`, the
      # panel's count); a completed recording asks nothing more, and its
      # rows are the window the panel's webview reports
      # (`RequestPanelVM.setViewport`, relayed to this primary).
      debugger.store.requestRequestSpansSince()
      let files = debugger.session.fileTreeVM
      if not files.isNil:
        if hosted.sourceFiles.len > 0:
          files.setRoot(sourceFileTree(hosted.sourceFiles))
        files.onOpenFile = proc(path: string) =
          if not theHost.openFileListener.isNil:
            theHost.openFileListener(path)
      if not session.lowLevelCodeVM.isNil and theHost.lowLevelShown:
        session.lowLevelCodeVM.setShown(true)
      theHost.sync.addPrimary(id, debugger.session)
      if theHost.active.val == id or theHost.active.val.len == 0:
        theHost.activate(id)
      theHost.hosted.val = theHost.hosted.val + 1
  # Tracepoint sweeps answer with an event, not a response
  # (`Handler::run_tracepoints`).
  backend.onEvent proc(event: JsonNode) =
    if event.isNil or event.kind != JObject or
       event{"kind"}.getStr("") != "ct/tracepoint-results":
      return
    var hits: seq[TracepointSweepHit] = @[]
    for stop in event{"data", "results"}.getElems:
      hits.add TracepointSweepHit(
        tracepointId: stop{"tracepointId"}.getInt(0),
        rrTicks: stop{"rrTicks"}.getBiggestInt(0).uint64,
        path: stop{"path"}.getStr(""),
        line: stop{"line"}.getBiggestInt(0).int,
        errorMessage: stop{"errorMessage"}.getStr(""))
    debugger.store.applyTracepointResults(hosted.tracepoints, hits)
    # The Trace Log lists the sweep's hits: the panel `addTracepoint` opens.
    if not debugger.session.traceLogVM.isNil:
      debugger.session.traceLogVM.setSweepHits(hits,
        int(debugger.store.eventLog.maxRRTicks.val))
  debugger.followBackendMoves()

proc deliverEvent*(host: VsCodeHost; id: string; message: JsonNode) =
  ## A DAP event of debug session `id` (`{"event", "body"}`), as the
  ## extension's tracker saw it leave the adapter.
  if not host.sessions.hasKey(id) or message.isNil or
     message.kind != JObject:
    return
  let body = message{"body"}
  let event = %*{"kind": message{"event"}.getStr(""),
                 "data": (if body.isNil: newJObject() else: body)}
  # A copy: attaching on the first stop registers more handlers (the stop
  # loader's) while this one runs.
  let handlers = host.sessions[id].handlers
  for handler in handlers:
    handler(event)

proc closeSession*(host: VsCodeHost; id: string) =
  ## Debug session `id` ended.
  if not host.sessions.hasKey(id):
    return
  host.sync.removePrimary(id)
  if not host.sessions[id].followDispose.isNil:
    host.sessions[id].followDispose()
  host.sessions[id].debugger.dispose()
  host.sessions.del(id)
  if host.active.val == id:
    host.active.val = host.sync.active

proc setSourceFiles*(host: VsCodeHost; id: string; paths: seq[string]) =
  ## The recording's source files (its `trace_paths.json`), for debug
  ## session `id`'s file tree.
  if not host.sessions.hasKey(id):
    return
  host.sessions[id].sourceFiles = paths
  let s = host.sync.primary(id)
  if not s.isNil and not s.fileTreeVM.isNil:
    s.fileTreeVM.setRoot(sourceFileTree(paths))

proc onOpenFile*(host: VsCodeHost; listener: proc(path: string)) =
  host.openFileListener = listener

proc revealFile*(host: VsCodeHost; path: string) =
  ## The editor showed `path`: the file tree reveals it (the file-tree role's
  ## floor: selection follows the editor).
  let s = host.sync.primary(host.active.val)
  if not s.isNil and not s.fileTreeVM.isNil:
    s.fileTreeVM.expandToFile(path)

proc activeSession(host: VsCodeHost): SessionViewModel =
  host.sync.primary(host.active.val)

proc showValueOrigin*(host: VsCodeHost; expression: string) =
  ## Where `expression`'s value came from, at the current stop: the State
  ## pane's origin view of the active session.
  let s = host.activeSession
  if s.isNil or s.stateVM.isNil:
    return
  s.stateVM.onShowOrigin(expression, s.store.debugger.val.location)

proc runTracepoint*(host: VsCodeHost; path: string; line: int;
                    expression: string) =
  ## Run a tracepoint logging `expression` at `path`:`line` over the whole
  ## recording of the active session; its hits reach the Trace Log and the
  ## point list when the sweep answers.
  let id = host.active.val
  if not host.sessions.hasKey(id):
    return
  let hosted = host.sessions[id]
  hosted.tracepoints.add TracepointSweepSpec(
    tracepointId: hosted.tracepoints.len, path: path, line: line,
    expression: expression)
  # A sweep's hits arrive as the `ct/tracepoint-results` event, which the
  # handler installed with the session applies; the response follows that
  # event with an empty body (`Handler::run_tracepoints`,
  # src/db-backend/src/dap_handler.rs) and carries nothing to apply. Only a
  # refusal, which `callRequest` reports as `null`, needs saying here: it is
  # said on the tracepoint's row, as an errored sweep is.
  let debugger = hosted.debugger
  let specs = hosted.tracepoints
  let spec = specs[^1]
  onComplete(debugger.backend.send("ct/run-tracepoints",
      tracepointSweepRequest(specs)),
    proc(response: JsonNode) =
      if not responseSucceeded(response):
        debugger.store.applyTracepointResults(@[spec], @[TracepointSweepHit(
          tracepointId: spec.tracepointId, path: path, line: line,
          errorMessage: TracepointRunRefused)], replaceHits = false),
    proc(message: string) =
      debugger.store.applyTracepointResults(@[spec], @[TracepointSweepHit(
        tracepointId: spec.tracepointId, path: path, line: line,
        errorMessage: tracepointRefusalText(message))],
        replaceHits = false))

proc onFlowLines*(host: VsCodeHost;
                  listener: proc(path: string; lines: seq[FlowLineValue];
                                 loops: seq[FlowLoopLine])) =
  ## Call `listener` with the active session's flow, one line of text per
  ## source line and the lines its loop controls go on (`flow_line_values`),
  ## whenever it changes: what VS Code draws after each line and in an inset
  ## above each loop.
  let theHost = host
  createRoot proc(dispose: proc()) =
    createEffect proc() =
      discard theHost.hosted.val
      let id = theHost.active.val
      let s = theHost.sync.primary(id)
      if s.isNil or s.flowVM.isNil:
        listener("", @[], @[])
        return
      let window = s.flowVM.layoutWindow.val
      let path = s.flowVM.windowPath.val
      let debugger = s.store.debugger.val
      listener(path, flowLineValues(window, debugger.rrTicks.int),
               flowLoopLines(window, debugger.location.line))

type
  ScratchpadAddOutcome* = enum
    ## What the editor's "Add to Scratchpad" did (Scratchpad-Pane.md § Adding
    ## Values, "An editor selection (VS Code)").
    saNoSession   ## no session is hosted: nothing can be evaluated, nothing added
    saAdded       ## a local or a watch of the stop, added as the State pane shows it
    saEvaluated   ## evaluated through the watch path, and its value added
    saError       ## evaluated, and the scratchpad shows why it has no value

proc addToScratchpad*(host: VsCodeHost; expression: string;
                      done: proc(outcome: ScratchpadAddOutcome;
                                 detail: string) = nil) =
  ## Add `expression`'s value at the current stop to the active session's
  ## scratchpad: the editor's "Add to scratchpad".
  ##
  ## A local or a watch of that name is added as the State pane shows it, with
  ## no request. Anything else is EVALUATED at the stop through the watch path
  ## (`sdk/expression_eval.evaluateAtStop`, one `ct/load-locals` carrying it as
  ## a watch expression), without changing the State pane's watch list. A
  ## failed evaluation still adds an entry: an error value saying why. `done`
  ## is called once with the outcome and, for `saError` / `saNoSession`, why.
  let report = proc(outcome: ScratchpadAddOutcome; detail: string) =
    if not done.isNil: done(outcome, detail)
  let s = host.activeSession
  if s.isNil or s.scratchpadVM.isNil:
    report(saNoSession, "no CodeTracer session is being debugged")
    return
  let expr = expression.strip
  for rows in [s.store.locals.locals.val, s.store.locals.watches.val]:
    for v in rows:
      if v.name == expr:
        s.scratchpadVM.addValue(ScratchpadValueEntry(
          expression: v.name, valueText: v.value, typeName: v.typeName,
          hasChildren: v.hasChildren, children: v.children))
        report(saAdded, "")
        return
  let scratchpad = s.scratchpadVM
  s.store.evaluateAtStop(expr, proc(answer: ExpressionAnswer) =
    scratchpad.addValue(scratchpadEntryOf(answer))
    if answer.kind == eaValue: report(saEvaluated, "")
    else: report(saError, answer.reason))

proc moveInHistory*(host: VsCodeHost; back: bool) =
  ## The debug toolbar's history back / forward: move the active session's
  ## jump-history cursor one entry and jump there (`DebugControlsVM`).
  let s = host.activeSession
  if s.isNil or s.debugControlsVM.isNil:
    return
  if back: s.debugControlsVM.goBack() else: s.debugControlsVM.goForward()

# ---------------------------------------------------------------------------
# The Low Level Code panel (Shared-DOM-Front-Ends D7.2): the session's
# `LowLevelCodeVM`, mirrored into the panel's webview like every other
# panel's ViewModel. The host decides what the pane lists: the stop's
# machine code (the stop loader's `ct/load-asm-function`, while a panel is
# open), or the generated C of a Nim recording (View Generated C Source, the
# shared presenter `generated_code_presenter.showGeneratedCode`).
# ---------------------------------------------------------------------------

proc nodeReadText(path: cstring): JsObject {.importjs: """
  (function (p) {
    try { return { ok: true, text: require('fs').readFileSync(p, 'utf8') }; }
    catch (e) { return { ok: false, text: '', message: String(e && e.message || e) }; }
  })(#)""".}
proc nodeListDir(path: cstring): seq[cstring] {.importjs: """
  (function (p) {
    try {
      var fs = require('fs'), path = require('path');
      return fs.readdirSync(p).map(function (n) { return path.join(p, n); })
        .filter(function (f) { try { return fs.statSync(f).isFile(); } catch (e) { return false; } })
        .sort();
    } catch (e) { return []; }
  })(#)""".}

proc readRecordedText*(traceFolder, path: string): RecordedText =
  ## A file of the recording, from disk: the path itself (a Nim recording's
  ## nimcache, the sources a local recording names), else the recording's
  ## own copy under `files/` (an imported or self-contained recording).
  var tried: seq[string] = @[path]
  if traceFolder.len > 0:
    tried.add traceFolder & "/files/" & path.strip(leading = true,
                                                   trailing = false,
                                                   chars = {'/'})
  var message = ""
  for p in tried:
    let r = nodeReadText(cstring(p))
    if r["ok"].to(bool):
      return (ok: true, text: $r["text"].to(cstring), message: "")
    if message.len == 0:
      message = $r["message"].to(cstring)
  (ok: false, text: "", message: message)

proc recordingNimcacheFiles*(traceFolder: string): seq[string] =
  ## The generated C files of a recording's `nimcache/` folder: where
  ## `ct record` keeps a Nim program's C and source maps.
  if traceFolder.len == 0:
    return
  for f in nodeListDir(cstring(traceFolder & "/nimcache")):
    if isGeneratedNimC($f):
      result.add $f

proc anyGeneratedNimC(files: openArray[string]): bool =
  for f in files:
    if isGeneratedNimC(f):
      return true

proc notice(host: VsCodeHost; message: string) =
  if message.len > 0 and not host.noticeListener.isNil:
    host.noticeListener(message)

proc onNotice*(host: VsCodeHost; listener: proc(message: string)) =
  ## Where the host says what a Low Level Code gesture could not do.
  host.noticeListener = listener

proc setLowLevelShown*(host: VsCodeHost; shown: bool) =
  ## A Low Level Code panel was opened (or the last one closed): every hosted
  ## session's stop loader asks for its stop's listing while one is open.
  host.lowLevelShown = shown
  for id in host.sessions.keys:
    let s = host.sync.primary(id)
    if not s.isNil and not s.lowLevelCodeVM.isNil:
      s.lowLevelCodeVM.setShown(shown)

proc markStopCRow(pane: LowLevelCodeVM; cLine: int) =
  ## A listing of the stop's own C file marks the stop's C line, which the
  ## engine names: a Nim line maps to several C rows, and the first of them
  ## is often not where the program is stopped (as the desktop marks it).
  if pane.isNil or cLine <= 0:
    return
  for row in pane.instructions.val:
    if row.offset == int64(cLine):
      pane.setActiveOffset(int64(cLine))
      return

proc showGeneratedCIn(host: VsCodeHost; hosted: HostedDebugSession;
                      session: SessionViewModel; path: string; line: int;
                      stopCLine: int): string

proc followStopWithGeneratedC(host: VsCodeHost; hosted: HostedDebugSession;
                              session: SessionViewModel) =
  ## A generated C listing follows the stop (Generated-Code-Listing GCL-D28,
  ## as the desktop's `ui/generated_code` does): at each new stop in a Nim
  ## source the listing is shown again for the stop's line, the row of the
  ## stop's C line marked. View Disassembly clears the listing
  ## (`showDisassembly`), and with it this follower's reason to act.
  if hosted.followingGeneratedC:
    return
  hosted.followingGeneratedC = true
  let store = session.store
  let pane = session.lowLevelCodeVM
  let theHost = host
  createRoot proc(dispose: proc()) =
    hosted.followDispose = dispose
    createEffect proc() =
      let stop = store.stop.val
      let identity = stopIdentityOf(store.debugger.val)
      untrack(proc() =
        let shownAt = pane.generatedAtStop.val
        if shownAt.len == 0 or shownAt == identity or
           not generated_code_presenter.isNimSource(stop.path) or stop.line <= 0:
          return
        discard theHost.showGeneratedCIn(hosted, session, stop.path, stop.line,
          (if stop.cPath.len > 0: stop.cLine else: 0)))

proc showGeneratedCIn(host: VsCodeHost; hosted: HostedDebugSession;
                      session: SessionViewModel; path: string; line: int;
                      stopCLine: int): string =
  var files: seq[string] = @[]
  if not session.fileTreeVM.isNil:
    recordedPathsOf(session.fileTreeVM.rootEntry.val, files)
  let nimcache = recordingNimcacheFiles(hosted.traceFolder)
  if not files.anyGeneratedNimC:
    files.add nimcache
  let folder = hosted.traceFolder
  let pane = session.lowLevelCodeVM
  let theHost = host
  host.followStopWithGeneratedC(hosted, session)
  showGeneratedCode(session.generatedCodeVM, pane, NimCTargetId, path, line,
    session.store.stop.val, files,
    proc(p: string; done: proc(r: RecordedText)) =
      done(readRecordedText(folder, p)),
    proc(failure: string) =
      if failure.len > 0:
        theHost.notice(failure)
      else:
        markStopCRow(pane, stopCLine))

proc showGeneratedC*(host: VsCodeHost; path: string; line: int): string =
  ## View Generated C Source at `path:line` (the editor's caret): the C the
  ## Nim compiler generated for it, from the active session's recording, in
  ## the Low Level Code pane, the caret's rows marked. "" when it is shown
  ## (or being built), else why it cannot be.
  let id = host.active.val
  let session = host.sync.primary(id)
  if session.isNil or not host.sessions.hasKey(id) or
     session.lowLevelCodeVM.isNil:
    return "View Generated C Source: there is no recording to read it from"
  if not generated_code_presenter.isNimSource(path):
    return "View Generated C Source works in Nim files; " &
      (if path.len == 0: "the editor has no file" else: path & " is not one")
  let stop = session.store.stop.val
  let cLine = if stop.cPath.len > 0 and stop.path == path and
                 stop.line == line: stop.cLine
              else: 0
  host.showGeneratedCIn(host.sessions[id], session, path, line, cLine)

proc showDisassembly*(host: VsCodeHost) =
  ## View Disassembly: the stop's machine code in the Low Level Code pane.
  ## The pane is where a generated C listing is shown too, and the stop loader
  ## leaves a listing painted at the stop alone, so one on screen is cleared
  ## and the stop's code asked for again.
  let id = host.active.val
  let session = host.sync.primary(id)
  if session.isNil or session.lowLevelCodeVM.isNil:
    return
  let vm = session.lowLevelCodeVM
  if vm.generatedAtStop.val.len > 0:
    vm.clearInstructions()
  if host.sessions.hasKey(id):
    host.sessions[id].debugger.stops.reload(spLowLevelCode)

proc instructionStep*(host: VsCodeHost; operation: string): InstructionStepRequest =
  ## A step pressed while the Low Level Code panel has the focus: the DAP
  ## request that steps by instruction when the active session's engine does
  ## (`LowLevelCodeVM.instructionStepRequest`), else not offered, with the
  ## words that say so.
  let session = host.activeSession
  if session.isNil or session.lowLevelCodeVM.isNil:
    return InstructionStepRequest(offered: false)
  session.lowLevelCodeVM.instructionStepRequest(operation)

# ---------------------------------------------------------------------------
# Nim compile-time tracing (`viewmodels/nim_tracing_vm`): what the caret
# offers, the nimsuggest query, and what its answer means are the shared
# ViewModel's; the extension runs codetracer-nim's nimsuggest (`--v3
# --stdin`, as the terminal and GPUI do) and opens the recording as a debug
# session of its own.
# ---------------------------------------------------------------------------

proc nimTraceBegin*(host: VsCodeHost; action: NimTraceAction; path: string;
                    line, column: int; text: string): JsonNode =
  ## Start tracing `action` at the caret: `{ok, command, line, message}` —
  ## the line to type to nimsuggest when it started, else why not.
  let lines = text.splitLines()
  let ok = host.nimTrace.begin(NimTraceRequest(action: action, path: path,
                                               line: line, column: column),
                               lines)
  %*{"ok": ok,
     "command": (if ok: nimsuggestCommandOf(host.nimTrace.request) else: ""),
     "line": host.nimTrace.request.line,
     "message": host.nimTrace.message}

proc nimTraceAnswered*(output: string): bool =
  ## nimsuggest has printed the trace query's answer (the recording, when
  ## there is one, is closed before it prints it).
  nimsuggestAnswered(output)

proc nimTraceSettle*(host: VsCodeHost; output: string;
                     exists: proc(path: string): bool): JsonNode =
  ## nimsuggest answered (or exited) with `output`: `{tracePath, message}`,
  ## the recording it wrote, or "" and why there is none.
  let vm = host.nimTrace
  if not vm.running:
    return %*{"tracePath": "", "message": vm.message}
  let produced = nimsuggestTracePath(output)
  if produced.len == 0 or not exists(produced):
    var why = ""
    var last = ""
    for raw in output.splitLines():
      let l = raw.strip(chars = Whitespace + {'>'})
      if "Error:" in l and why.len == 0:
        why = l
      if l.len > 0:
        last = l
    if why.len > 0:
      vm.refuse(why)
    elif produced.len > 0:
      vm.fail(ntfNoRecording, produced & " is not there")
    else:
      vm.refuse("No trace result at this position")
    return %*{"tracePath": "", "message": vm.message}
  vm.succeed(produced)
  %*{"tracePath": produced, "message": vm.message}

proc nimTraceFail*(host: VsCodeHost; failure: NimTraceFailure; detail: string): string =
  ## The trace could not run (no nimsuggest, a timeout): the words to say.
  host.nimTrace.fail(failure, detail)
  host.nimTrace.message

proc attachWebview*(host: VsCodeHost; post: proc(message: JsObject)):
    SyncChannel =
  ## Serve a webview panel whose `postMessage` is `post`; it mirrors the
  ## active session.
  result = newHostWebviewChannel(post)
  host.sync.attach(result)

proc detachWebview*(host: VsCodeHost; channel: SyncChannel) =
  host.sync.detach(channel)
  channel.close()

proc dispose*(host: VsCodeHost) =
  for hosted in host.sessions.values:
    hosted.debugger.dispose()
  host.sessions.clear()
  host.sync.dispose()
  if not host.disposeRoot.isNil:
    host.disposeRoot()

# ---------------------------------------------------------------------------
# The extension's API (CommonJS exports)
# ---------------------------------------------------------------------------

const ctBuildRevision* = block:
  ## The codetracer revision this bundle was built from: what the replay
  ## server names in its `initialize` response (`ctBuildRevision`, the
  ## revision `replay-server --build-revision` prints), compared by the
  ## extension so a replay server of another build is named rather than
  ## silently leaving the panels empty. "unknown" outside a git checkout.
  let rev = staticExec("git -C '" & currentSourcePath().parentDir &
                       "' rev-parse HEAD").strip
  if rev.len == 40 and rev.allCharsInSet(HexDigits): rev else: "unknown"

proc ctHostBuildRevision(): cstring {.exportc.} =
  cstring(ctBuildRevision)

proc ctHostCreate(): VsCodeHost {.exportc.} =
  newVsCodeHost()

proc ctHostOpenSession(host: VsCodeHost; id, traceFolder: cstring;
                       send: JsObject) {.exportc.} =
  host.openSession($id, $traceFolder, send)

proc ctHostDeliverEvent(host: VsCodeHost; id: cstring;
                        message: JsObject) {.exportc.} =
  host.deliverEvent($id, jsonOf(message))

proc ctHostActivate(host: VsCodeHost; id: cstring) {.exportc.} =
  host.activate($id)

proc ctHostCloseSession(host: VsCodeHost; id: cstring) {.exportc.} =
  host.closeSession($id)

proc ctHostAttachWebview(host: VsCodeHost;
                         post: proc(message: JsObject)): SyncChannel
    {.exportc.} =
  host.attachWebview(post)

proc ctHostDeliverFromWebview(channel: SyncChannel;
                              data: JsObject): bool {.exportc.} =
  channel.deliverFromWebview(data)

proc ctHostDetachWebview(host: VsCodeHost; channel: SyncChannel)
    {.exportc.} =
  host.detachWebview(channel)

proc ctHostShowValueOrigin(host: VsCodeHost; expression: cstring)
    {.exportc.} =
  host.showValueOrigin($expression)

proc ctHostRunTracepoint(host: VsCodeHost; path: cstring; line: int;
                         expression: cstring) {.exportc.} =
  host.runTracepoint($path, line, $expression)

proc ctHostOnFlowLines(host: VsCodeHost;
                       listener: proc(path: cstring; lines, loops: JsObject))
    {.exportc.} =
  host.onFlowLines(proc(path: string; lines: seq[FlowLineValue];
                        loops: seq[FlowLoopLine]) =
    var lineArr = newJArray()
    for l in lines:
      lineArr.add %*{"line": l.line, "text": l.text}
    var loopArr = newJArray()
    for l in loops:
      loopArr.add %*{"line": l.line, "locationInside": l.locationInside}
    listener(cstring(path), jsOf(lineArr), jsOf(loopArr)))

proc ctHostAddToScratchpad(host: VsCodeHost; expression: cstring;
                           done: proc(outcome, detail: cstring)) {.exportc.} =
  ## `done(outcome, detail)`: `outcome` is the `ScratchpadAddOutcome` name
  ## without its prefix (`noSession`, `added`, `evaluated`, `error`).
  host.addToScratchpad($expression,
    proc(outcome: ScratchpadAddOutcome; detail: string) =
      if not done.isNil:
        let name = case outcome
          of saNoSession: "noSession"
          of saAdded: "added"
          of saEvaluated: "evaluated"
          of saError: "error"
        done(cstring(name), cstring(detail)))

proc ctHostSetSourceFiles(host: VsCodeHost; id: cstring;
                          paths: seq[cstring]) {.exportc.} =
  var files: seq[string] = @[]
  for p in paths: files.add $p
  host.setSourceFiles($id, files)

proc ctHostOnOpenFile(host: VsCodeHost; listener: proc(path: cstring))
    {.exportc.} =
  host.onOpenFile(proc(path: string) = listener(cstring(path)))

proc ctHostRevealFile(host: VsCodeHost; path: cstring) {.exportc.} =
  host.revealFile($path)

proc ctHostHistory(host: VsCodeHost; back: bool) {.exportc.} =
  host.moveInHistory(back)

proc ctHostDispose(host: VsCodeHost) {.exportc.} =
  host.dispose()

proc ctHostSetLowLevelShown(host: VsCodeHost; shown: bool) {.exportc.} =
  host.setLowLevelShown(shown)

proc ctHostOnNotice(host: VsCodeHost; listener: proc(message: cstring))
    {.exportc.} =
  host.onNotice(proc(message: string) = listener(cstring(message)))

proc ctHostShowGeneratedC(host: VsCodeHost; path: cstring; line: int): cstring
    {.exportc.} =
  ## "" when the listing is shown (or being built), else why it cannot be.
  cstring(host.showGeneratedC($path, line))

proc ctHostShowDisassembly(host: VsCodeHost) {.exportc.} =
  host.showDisassembly()

proc ctHostInstructionStep(host: VsCodeHost; operation: cstring): JsObject
    {.exportc.} =
  ## `{offered, command, args, note}`: the DAP request a step pressed in the
  ## Low Level Code panel sends (`offered`), or why it goes by line.
  let r = host.instructionStep($operation)
  jsOf(%*{"offered": r.offered, "command": r.command,
          "args": (if r.args.isNil: newJObject() else: r.args),
          "note": r.note})

proc ctHostNimTraceBegin(host: VsCodeHost; action, path: cstring;
                         line, column: int; text: cstring): JsObject
    {.exportc.} =
  ## `action`: `macro`, `static-block`, `constant` (`NimTraceAction`).
  var a = ntaMacro
  for candidate in NimTraceAction:
    if $candidate == $action:
      a = candidate
  jsOf(host.nimTraceBegin(a, $path, line, column, $text))

proc ctHostNimTraceAnswered(output: cstring): bool {.exportc.} =
  nimTraceAnswered($output)

proc ctHostNimTraceSettle(host: VsCodeHost; output: cstring;
                          exists: proc(path: cstring): bool): JsObject
    {.exportc.} =
  jsOf(host.nimTraceSettle($output,
    proc(p: string): bool = exists(cstring(p))))

proc ctHostNimTraceFail(host: VsCodeHost; noTool: bool; detail: cstring): cstring
    {.exportc.} =
  ## `noTool`: there is no nimsuggest to run; else the run failed (a
  ## timeout, a crash).
  cstring(host.nimTraceFail(if noTool: ntfNoLanguageServer else: ntfCompileError,
                            $detail))

{.emit: """
module.exports.ctHostCreate = ctHostCreate;
module.exports.ctHostBuildRevision = ctHostBuildRevision;
module.exports.ctHostOpenSession = ctHostOpenSession;
module.exports.ctHostDeliverEvent = ctHostDeliverEvent;
module.exports.ctHostActivate = ctHostActivate;
module.exports.ctHostCloseSession = ctHostCloseSession;
module.exports.ctHostAttachWebview = ctHostAttachWebview;
module.exports.ctHostDeliverFromWebview = ctHostDeliverFromWebview;
module.exports.ctHostDetachWebview = ctHostDetachWebview;
module.exports.ctHostShowValueOrigin = ctHostShowValueOrigin;
module.exports.ctHostRunTracepoint = ctHostRunTracepoint;
module.exports.ctHostOnFlowLines = ctHostOnFlowLines;
module.exports.ctHostSetSourceFiles = ctHostSetSourceFiles;
module.exports.ctHostOnOpenFile = ctHostOnOpenFile;
module.exports.ctHostRevealFile = ctHostRevealFile;
module.exports.ctHostAddToScratchpad = ctHostAddToScratchpad;
module.exports.ctHostHistory = ctHostHistory;
module.exports.ctHostDispose = ctHostDispose;
module.exports.ctHostSetLowLevelShown = ctHostSetLowLevelShown;
module.exports.ctHostOnNotice = ctHostOnNotice;
module.exports.ctHostShowGeneratedC = ctHostShowGeneratedC;
module.exports.ctHostShowDisassembly = ctHostShowDisassembly;
module.exports.ctHostInstructionStep = ctHostInstructionStep;
module.exports.ctHostNimTraceBegin = ctHostNimTraceBegin;
module.exports.ctHostNimTraceAnswered = ctHostNimTraceAnswered;
module.exports.ctHostNimTraceSettle = ctHostNimTraceSettle;
module.exports.ctHostNimTraceFail = ctHostNimTraceFail;
""".}
