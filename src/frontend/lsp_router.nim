import
  std/[asyncjs, jsffi, strutils, tables],
  types,
  lang,
  lib/[monaco_lib, jslib, logging],
  lsp_js_bindings,
  lsp_paths

when not defined(js):
  {.error: "lsp_router can only be used with the JavaScript backend.".}

type
  EditorEntry = ref object
    editor: MonacoEditor
    owner: cstring
    kind: string
  SyncedEntry = ref object
    editorId: int
    path: string
    uri: string
    languageId: string
    lspKind: string
    editor: MonacoEditor
    model: MonacoTextModel
    opened: bool
    snapshot: bool
  PathCandidate = object
    path: string
    snapshot: bool

const
  baseMarkerOwner = cstring("codetracer-lsp")
  diagnosticsMethod = cstring"textDocument/publishDiagnostics"
  didOpenMethod = cstring"textDocument/didOpen"
  didChangeMethod = cstring"textDocument/didChange"
  didCloseMethod = cstring"textDocument/didClose"
  diagnosticIdentifier = cstring"codetracer-diagnostics"

var
  entriesByPath = initTable[string, EditorEntry]()
  pathsByEditor = initTable[int, seq[string]]()
  diagnosticsHandlers = initTable[string, JsObject]()
  fsModuleCache: JsObject
  syncedByEditorId = initTable[int, SyncedEntry]()
  clientsByKind = initTable[string, JsObject]()
  documentObservers = initTable[string, seq[proc () {.closure.}]]()
  diagnosticsObservers: seq[proc (path, uri: string; version: uint64; diagnostics: JsObject) {.closure.}] = @[]
  readyKinds = initTable[string, bool]()

proc detachLspDiagnostics*(kind: string)
proc requestDiagnostics(entry: SyncedEntry)
proc processDiagnosticResult(entry: SyncedEntry; response: JsObject;
                             requestedVersion = 0'u64)
proc buildMarker(diag: JsObject): JsObject
proc buildMarkers(params: JsObject): JsObject
proc notifyDocumentObservers(kind: string)
proc registerDocumentObserver*(kind: string; observer: proc () {.closure.})
proc kindReady(kind: string): bool
proc markClientReady*(kind: string)
proc usesPullDiagnostics(kind: string): bool

proc decodeUriComponent(value: cstring): cstring {.importjs: "decodeURIComponent(#)".}
proc clientOnNotification(
  client: JsObject;
  methodName: cstring;
  handler: proc(params: JsObject) {.closure.}
): JsObject {.importjs: "#.onNotification(#, #)".}
proc sendDiagnosticsRequest(
  client: JsObject;
  params: JsObject;
  handler: proc(response: JsObject) {.closure.};
  errorHandler: proc(error: JsObject) {.closure.}
) {.importjs: "(function(c,p,h,e){ var promise = c.sendRequest('textDocument/diagnostic', p); if (promise && typeof promise.then === 'function'){ promise.then(h, e); } })(#, #, #, #)".}

proc sendInitializePromise(client: JsObject): JsObject {.importjs: "#.onReady()".}
proc sendNotification(client: JsObject; methodName: cstring; payload: JsObject) {.importjs: "#.sendNotification(#, #)".}
proc logPayload(prefix: cstring; payload: JsObject) {.importjs: "console.log(#, JSON.stringify(#, null, 2))".}
proc lspDebug(): bool {.importjs: "(globalThis.ctLspDebug === true)".}
  ## Document notifications are logged only when a developer sets
  ## `globalThis.ctLspDebug = true`, and then only by size: a didOpen or a
  ## didChange carries document text, and printing it on every keystroke
  ## (pretty-printed JSON, on the console) is a cost proportional to the
  ## document.
proc logDocumentSync(prefix: cstring; params: JsObject) {.importjs:
  "((p, x) => console.log(p, x.textDocument.uri, JSON.stringify(x).length + ' bytes'))(#, #)".}
proc objectKeys(obj: JsObject): JsObject {.importjs: "Object.keys(#)".}

proc disposeListener(handle: JsObject) =
  if handle.isNil:
    return
  try:
    discard call0(field(handle, "dispose"))
  except CatchableError:
    discard

proc monacoSetModelMarkers(model: MonacoTextModel; owner: cstring; markers: JsObject) {.importjs: "monaco.editor.setModelMarkers(#, #, #)".}
proc setFieldInt(target: JsObject; name: cstring; value: int) {.importjs: "#[#] = #".}

proc nodeRequireAvailable(): bool {.importjs: "(typeof require === 'function')".}

proc ensureFsModule(): JsObject =
  ## Node's `fs`, in the desktop's renderer; nil in a browser page, which has
  ## no `require` (the browser deployment loads this renderer too).
  if fsModuleCache.isNil and nodeRequireAvailable():
    fsModuleCache = requireModule("fs")
  fsModuleCache

proc newPosition(line: int; character: int): JsObject =
  let pos = newObject()
  setFieldInt(pos, "line", line)
  setFieldInt(pos, "character", character)
  pos

proc pathExists(path: string): bool =
  if path.len == 0:
    return false
  # A browser page answers "no" for every path: it cannot look at the disk.
  # Asked through `require` there, the check threw a JavaScript
  # ReferenceError, which `except CatchableError` does not catch, out of the
  # editor's creation, and the browser deployment opened no editor for a
  # recording whose source has a copy in the recording's files/.
  let fsModule = ensureFsModule()
  if fsModule.isNil:
    return false
  try:
    cast[bool](call1(field(fsModule, "existsSync"), toJs(path.cstring)))
  except:
    false

proc normalizeKind(kind: string): string =
  if kind.len == 0:
    ""
  else:
    kind.toLowerAscii()

proc ownerForKind(kind: string): cstring =
  let normalized = normalizeKind(kind)
  if normalized.len == 0:
    baseMarkerOwner
  else:
    cstring($baseMarkerOwner & ":" & normalized)

proc getClient(kind: string): JsObject =
  let key = normalizeKind(kind)
  if clientsByKind.hasKey(key):
    clientsByKind[key]
  else:
    nil

proc uriToNormalizedPath(uri: string): string =
  if uri.len == 0:
    return ""
  var processed = uri
  if processed.startsWith("file://"):
    processed = processed["file://".len .. ^1]
    if processed.len == 0:
      return ""
    if processed[0] != '/':
      processed = "/" & processed
  try:
    processed = $decodeUriComponent(processed.cstring)
  except CatchableError:
    discard
  result = normalizePathString(processed)
  if result.len == 0 and processed.len > 0:
    result = processed

proc traceSnapshotPath(data: Data; originalPath: string): string =
  if data.isNil or data.trace.isNil:
    return ""
  if originalPath.len == 0 or originalPath[0] != '/':
    return ""
  if data.trace.outputFolder.isNil:
    return ""
  let root = normalizePathString($data.trace.outputFolder)
  if root.len == 0:
    return ""
  let candidate = root & "/files" & originalPath
  if pathExists(candidate):
    candidate
  else:
    ""

proc containsCandidate(results: seq[PathCandidate]; path: string): bool =
  for candidate in results:
    if candidate.path == path:
      return true
  false

proc candidatePaths(data: Data; rawPath: string): seq[PathCandidate] =
  if data.isNil:
    return @[]
  var results: seq[PathCandidate] = @[]
  let normalized = normalizePathString(rawPath)
  if normalized.len > 0:
    results.add(PathCandidate(path: normalized, snapshot: false))
  let snapshot = traceSnapshotPath(data, if normalized.len > 0: normalized else: rawPath)
  if snapshot.len > 0:
    let normalizedSnapshot = normalizePathString(snapshot)
    if normalizedSnapshot.len > 0 and not containsCandidate(results, normalizedSnapshot):
      results.add(PathCandidate(path: normalizedSnapshot, snapshot: true))
  results

proc lspKindForLang(lang: Lang): string =
  ## The LSP server family for a file's language.  Answered on the SOURCE
  ## LANGUAGE axis: a language server does not care whether the program ran
  ## natively or as a wasm module, so `LangRust` and `LangRustWasm` were one
  ## answer by construction rather than by a hand-written `of LangRust,
  ## LangRustWasm` merge (which is what this used to be, beside an
  ## `of LangRuby, LangRubyDb` merge whose first half LRS-4 deleted).  LRS-5's
  ## second deletion round removed `LangRustWasm` itself, so the merge this
  ## rewrite made unnecessary is now also impossible to write; the `case` over
  ## the axis is unchanged.
  case sourceLanguageOf(lang)
  of slRuby:
    "ruby"
  of slRust:
    "rust"
  of slNim:
    "nim"
  else:
    ""

proc pickSyncCandidate(paths: seq[PathCandidate]): PathCandidate =
  var fallback: PathCandidate
  for candidate in paths:
    if candidate.path.len == 0:
      continue
    if not candidate.snapshot and pathExists(candidate.path):
      return candidate
    if fallback.path.len == 0:
      fallback = candidate
  fallback

proc sendDidClose(entry: SyncedEntry)

proc ensureDocumentOpened(entry: SyncedEntry) =
  if entry.isNil or entry.model.isNil:
    return
  let client = getClient(entry.lspKind)
  if client.isNil:
    entry.opened = false
    return
  if entry.opened:
    return
  let params = newObject()
  let textDoc = newObject()
  setField(textDoc, "uri", toJs(entry.uri.cstring))
  setField(textDoc, "languageId", toJs(entry.languageId.cstring))
  setFieldInt(textDoc, "version", entry.model.getVersionId())
  setField(textDoc, "text", toJs(entry.model.getValue()))
  setField(params, "textDocument", textDoc)
  if lspDebug(): logDocumentSync(cstring"[LSP didOpen]", params)
  sendNotification(client, didOpenMethod, params)
  entry.opened = true
  if usesPullDiagnostics(entry.lspKind):
    requestDiagnostics(entry)

proc jsToInt(value: JsObject; fallback: int = 0): int =
  if value.isNil:
    fallback
  else:
    cast[int](value)

proc clampZero(value: int): int =
  if value <= 0: 0 else: value

proc sendDidChange(entry: SyncedEntry; changeEvent: JsObject = nil) =
  if entry.isNil or entry.model.isNil:
    return
  let client = getClient(entry.lspKind)
  if client.isNil:
    entry.opened = false
    return
  if not entry.opened:
    ensureDocumentOpened(entry)
    if not entry.opened:
      return
  let params = newObject()
  let textDoc = newObject()
  setField(textDoc, "uri", toJs(entry.uri.cstring))
  setFieldInt(textDoc, "version", entry.model.getVersionId())
  setField(params, "textDocument", textDoc)

  let lineCount = entry.model.getLineCount()
  let lastLineNumber = if lineCount <= 0: 1 else: lineCount
  let endLine = if lineCount <= 0: 0 else: lineCount - 1
  var endChar = entry.model.getLineMaxColumn(lastLineNumber)
  if endChar > 0:
    dec endChar

  let lspChanges = newArray()
  if not changeEvent.isNil:
    let rawChanges = field(changeEvent, "changes")
    if not rawChanges.isNil and arrayLen(rawChanges) > 0:
      var idx = 0
      let count = arrayLen(rawChanges)
      while idx < count:
        let rawChange = arrayAt(rawChanges, idx)
        let lspChange = newObject()
        let rangeObj = field(rawChange, "range")
        if not rangeObj.isNil:
          let startLine = clampZero(jsToInt(field(rangeObj, "startLineNumber"), 1) - 1)
          let startCol = clampZero(jsToInt(field(rangeObj, "startColumn"), 1) - 1)
          let endLine = clampZero(jsToInt(field(rangeObj, "endLineNumber"), 1) - 1)
          let endCol = clampZero(jsToInt(field(rangeObj, "endColumn"), 1) - 1)
          let startPos = newPosition(startLine, startCol)
          let endPos = newPosition(endLine, endCol)
          let lspRange = newObject()
          setField(lspRange, "start", startPos)
          setField(lspRange, "end", endPos)
          setField(lspChange, "range", lspRange)
        let rangeLenField = field(rawChange, "rangeLength")
        if not rangeLenField.isNil:
          setFieldInt(lspChange, "rangeLength", jsToInt(rangeLenField, 0))
        let changeText = field(rawChange, "text")
        if not changeText.isNil:
          setField(lspChange, "text", changeText)
        push(lspChanges, lspChange)
        inc idx
  if arrayLen(lspChanges) == 0:
    # Only a change the event did not describe sends the whole document. The
    # text is read here and nowhere else: reading it on every keystroke
    # converted the whole document to a JavaScript string and back per key,
    # most of a keystroke's time on a large file.
    let change = newObject()
    setField(change, "text", toJs(entry.model.getValue()))
    push(lspChanges, change)
  setField(params, "contentChanges", lspChanges)
  if lspDebug(): logDocumentSync(cstring"[LSP didChange]", params)
  sendNotification(client, didChangeMethod, params)
  if usesPullDiagnostics(entry.lspKind):
    requestDiagnostics(entry)

proc sendDidClose(entry: SyncedEntry) =
  if entry.isNil or not entry.opened:
    return
  let client = getClient(entry.lspKind)
  if client.isNil:
    entry.opened = false
    return
  let params = newObject()
  let textDoc = newObject()
  setField(textDoc, "uri", toJs(entry.uri.cstring))
  setField(params, "textDocument", textDoc)
  logPayload(cstring"[LSP didClose]", params)
  sendNotification(client, didCloseMethod, params)
  entry.opened = false

proc requestDiagnostics(entry: SyncedEntry) =
  if entry.isNil:
    return
  if not usesPullDiagnostics(entry.lspKind):
    return
  if not kindReady(entry.lspKind):
    return
  let client = getClient(entry.lspKind)
  if client.isNil:
    return
  let params = newObject()
  let textDoc = newObject()
  setField(textDoc, "uri", toJs(entry.uri.cstring))
  setField(params, "textDocument", textDoc)
  setField(params, "identifier", toJs(diagnosticIdentifier))
  # The buffer version the server answers for: a pull result describes the
  # text as it was when this request went out, so observers can drop it when
  # the user typed after it (CTFEAT-M5 GS-AREQ2 stale-diagnostic rule).
  let requestedVersion =
    if entry.model.isNil: 0'u64
    else: uint64(max(0, entry.model.getVersionId()))
  sendDiagnosticsRequest(client, params, proc(response: JsObject) =
    processDiagnosticResult(entry, response, requestedVersion)
  , proc(error: JsObject) =
    cerror "[LSP diagnostics] " & $error
  )

proc removeSyncedEntry(editorId: int) =
  if not syncedByEditorId.hasKey(editorId):
    return
  let entry = syncedByEditorId[editorId]
  if not entry.isNil:
    sendDidClose(entry)
  syncedByEditorId.del(editorId)

proc reopenDocumentsForClient(kind: string) =
  for _, entry in syncedByEditorId:
    if not entry.isNil and normalizeKind(entry.lspKind) == normalizeKind(kind):
      ensureDocumentOpened(entry)
      requestDiagnostics(entry)

proc registerDiagnosticsObserver*(
    cb: proc(path, uri: string; version: uint64; diagnostics: JsObject) {.closure.}) =
  if not cb.isNil:
    diagnosticsObservers.add cb

proc notifyDiagnosticsObservers(path, uri: string; version: uint64; diagnostics: JsObject) =
  for cb in diagnosticsObservers:
    if not cb.isNil:
      try:
        cb(path, uri, version, diagnostics)
      except CatchableError:
        discard

proc applyDiagnosticsForUri(uri: string; diagItems: JsObject;
                            version = 0'u64) =
  ## `version`: the buffer version the diagnostics describe, 0 when unknown
  ## (a related document's report, or a server that sent none).
  let normalized = uriToNormalizedPath(uri)
  notifyDiagnosticsObservers(normalized, uri, version, diagItems)
  if normalized.len == 0 or not entriesByPath.hasKey(normalized):
    return
  let entry = entriesByPath[normalized]
  if entry.isNil or entry.editor.isNil:
    return
  let model = entry.editor.getModel()
  if model.isNil:
    return
  let markers = newArray()
  if not diagItems.isNil:
    var idx = 0
    let count = arrayLen(diagItems)
    while idx < count:
      let diag = arrayAt(diagItems, idx)
      push(markers, buildMarker(diag))
      inc idx
  monacoSetModelMarkers(model, entry.owner, markers)

proc processDiagnosticResult(entry: SyncedEntry; response: JsObject;
                             requestedVersion = 0'u64) =
  if response.isNil:
    return
  let diagItems = field(response, "items")
  applyDiagnosticsForUri(entry.uri, diagItems, requestedVersion)
  let relatedDocs = field(response, "relatedDocuments")
  if relatedDocs.isNil:
    return
  let keys = objectKeys(relatedDocs)
  let count = arrayLen(keys)
  var idx = 0
  while idx < count:
    let uriKey = arrayAt(keys, idx)
    if not uriKey.isNil:
      let uriCStr = toCString(uriKey)
      let uriText = $uriCStr
      let report = field(relatedDocs, uriCStr)
      if not report.isNil:
        applyDiagnosticsForUri(uriText, field(report, "items"))
    inc idx

proc registerSyncedEditor(component: EditorViewComponent; kind: string; candidates: seq[PathCandidate]) =
  if component.monacoEditor.isNil or component.tabInfo.isNil:
    return
  let choice = pickSyncCandidate(candidates)
  if choice.path.len == 0:
    return
  removeSyncedEntry(component.id)
  let model = component.monacoEditor.getModel()
  if model.isNil:
    return
  let entry = SyncedEntry(
    editorId: component.id,
    path: choice.path,
    uri: toFileUri(choice.path),
    languageId: component.tabInfo.lang.toCLang(),
    lspKind: kind,
    editor: component.monacoEditor,
    model: model,
    opened: false,
    snapshot: choice.snapshot
  )
  component.monacoEditor.onDidChangeModelContent(proc (event: JsObject) =
    sendDidChange(entry, event)
  )
  syncedByEditorId[component.id] = entry
  notifyDocumentObservers(kind)
  ensureDocumentOpened(entry)

proc lspDocumentOf*(editorId: int): tuple[kind, uri: string] =
  ## The language server family and the document URI this editor is synced
  ## under (`registerSyncedEditor`), or ("", "") when it is not synced. The
  ## shared editor's language features (`ui/shared_editor_lsp`) address the
  ## server with exactly the document the router opened.
  if not syncedByEditorId.hasKey(editorId):
    return ("", "")
  let entry = syncedByEditorId[editorId]
  if entry.isNil:
    return ("", "")
  (normalizeKind(entry.lspKind), entry.uri)

proc removeEditorPaths(editorId: int) =
  if not pathsByEditor.hasKey(editorId):
    return
  let paths = pathsByEditor[editorId]
  var entry: EditorEntry = nil
  for path in paths:
    if entriesByPath.hasKey(path):
      entry = entriesByPath[path]
      entriesByPath.del(path)
  if not entry.isNil and not entry.editor.isNil:
    let model = entry.editor.getModel()
    if not model.isNil:
      let markers = newArray()
      monacoSetModelMarkers(model, entry.owner, markers)
  pathsByEditor.del(editorId)
  removeSyncedEntry(editorId)

proc registerEntry(editorId: int; paths: seq[string]; entry: EditorEntry) =
  if paths.len == 0:
    return
  pathsByEditor[editorId] = paths
  for path in paths:
    entriesByPath[path] = entry

proc markerSeverity(level: int): int =
  case level
  of 1: 8      # Error
  of 2: 4      # Warning
  of 3: 2      # Information
  of 4: 1      # Hint
  else: 4

proc buildMarker(diag: JsObject): JsObject =
  let marker = newObject()
  setFieldInt(marker, "severity", markerSeverity(jsToInt(field(diag, "severity"), 2)))
  let message = field(diag, "message")
  if not message.isNil:
    setField(marker, "message", message)
  let range = field(diag, "range")
  let start = if range.isNil: nil else: field(range, "start")
  let finish = if range.isNil: nil else: field(range, "end")
  setFieldInt(marker, "startLineNumber", jsToInt(field(start, "line"), 0) + 1)
  setFieldInt(marker, "startColumn", jsToInt(field(start, "character"), 0) + 1)
  setFieldInt(marker, "endLineNumber", jsToInt(field(finish, "line"), 0) + 1)
  setFieldInt(marker, "endColumn", jsToInt(field(finish, "character"), 0) + 1)
  let codeField = field(diag, "code")
  if not codeField.isNil:
    setField(marker, "code", codeField)
  let source = field(diag, "source")
  if not source.isNil:
    setField(marker, "source", source)
  marker

proc buildMarkers(params: JsObject): JsObject =
  let markers = newArray()
  let diagnostics = field(params, "diagnostics")
  if diagnostics.isNil:
    return markers
  var idx = 0
  let count = arrayLen(diagnostics)
  while idx < count:
    let diag = arrayAt(diagnostics, idx)
    push(markers, buildMarker(diag))
    inc idx
  markers

proc handleDiagnostics(kind: string; params: JsObject) =
  if params.isNil:
    return
  let uriField = field(params, "uri")
  if uriField.isNil:
    return
  let uriStr = $toCString(uriField)
  let path = uriToNormalizedPath(uriStr)
  let verField = field(params, "version")
  var ver = 0'u64
  if not verField.isNil:
    try:
      ver = uint64(max(0, parseInt($toCString(verField))))
    except ValueError:
      ver = 0'u64
  notifyDiagnosticsObservers(path, uriStr, ver, field(params, "diagnostics"))
  if path.len == 0 or not entriesByPath.hasKey(path):
    return
  let entry = entriesByPath[path]
  if entry.isNil or entry.editor.isNil:
    return
  let model = entry.editor.getModel()
  if model.isNil:
    return
  let owner = entry.owner
  monacoSetModelMarkers(model, owner, buildMarkers(params))

proc registerLspEditor*(component: EditorViewComponent) =
  if component.isNil or component.data.isNil or component.monacoEditor.isNil or component.tabInfo.isNil:
    return
  if component.isExpansion:
    return
  let langValue = component.tabInfo.lang
  let kind = lspKindForLang(Lang(langValue))
  if kind.len == 0:
    return
  let pathValue = if component.path.isNil: "" else: $component.path
  var candidates: seq[PathCandidate] = @[]
  for candidate in candidatePaths(component.data, pathValue):
    if candidate.path.len == 0:
      continue
    if containsCandidate(candidates, candidate.path):
      continue
    candidates.add(candidate)
  if candidates.len == 0:
    return
  removeEditorPaths(component.id)
  let entry = EditorEntry(editor: component.monacoEditor, owner: ownerForKind(kind), kind: kind)
  let debugInfo = newObject()
  setFieldInt(debugInfo, "editorId", component.id)
  setField(debugInfo, "kind", toJs(kind.cstring))
  let pathArray = newArray()
  var registeredPaths: seq[string] = @[]
  for candidate in candidates:
    let pathValue = candidate.path
    push(pathArray, toJs(pathValue.cstring))
    if pathValue notin registeredPaths:
      registeredPaths.add(pathValue)
  setField(debugInfo, "paths", pathArray)
  logPayload(cstring"[LSP registerEditor]", debugInfo)
  registerEntry(component.id, registeredPaths, entry)
  registerSyncedEditor(component, kind, candidates)

proc unregisterLspEditor*(component: EditorViewComponent) =
  if component.isNil:
    return
  removeEditorPaths(component.id)

proc attachLspDiagnostics*(kind: string; client: JsObject) =
  if client.isNil:
    return
  let key = normalizeKind(kind)
  detachLspDiagnostics(kind)
  let handler = proc(params: JsObject) {.closure.} =
    handleDiagnostics(key, params)
  diagnosticsHandlers[key] = clientOnNotification(client, diagnosticsMethod, handler)
  clientsByKind[key] = client
  readyKinds[key] = true
  reopenDocumentsForClient(key)
  # Mirror the active client on `window.codetracerLspClients` so plain-JS
  # modules (such as the Monaco semantic-tokens provider) can call
  # `window.codetracerLsp.sendRequest(kind, method, params)`.  Implemented
  # inline (rather than via separate forward-declared procs) because Nim
  # JS targeting doesn't honour out-of-order `importjs` declarations.
  {.emit: """
    window.codetracerLsp = window.codetracerLsp || {};
    window.codetracerLsp.sendRequest = function(k, m, p) {
      return new Promise(function(resolve, reject) {
        try {
          var cli = window.codetracerLspClients && window.codetracerLspClients[k];
          if (!cli) { reject(new Error('LSP client not connected for ' + k)); return; }
          var pr = cli.sendRequest(m, p);
          if (pr && typeof pr.then === 'function') { pr.then(resolve, reject); }
          else { resolve(pr); }
        } catch (e) { reject(e); }
      });
    };
    window.codetracerLspClients = window.codetracerLspClients || {};
  """.}
  {.emit: ["window.codetracerLspClients[", key.cstring, "] = ", client, ";"].}

proc detachLspDiagnostics*(kind: string) =
  let key = normalizeKind(kind)
  if diagnosticsHandlers.hasKey(key):
    disposeListener(diagnosticsHandlers[key])
    diagnosticsHandlers.del(key)
  if clientsByKind.hasKey(key):
    clientsByKind.del(key)
  if readyKinds.hasKey(key):
    readyKinds.del(key)
  for _, entry in syncedByEditorId:
    if not entry.isNil and normalizeKind(entry.lspKind) == key:
      entry.opened = false

proc registerDocumentObserver*(kind: string; observer: proc () {.closure.}) =
  if observer.isNil:
    return
  let key = normalizeKind(kind)
  var handlers = documentObservers.getOrDefault(key, @[])
  handlers.add(observer)
  documentObservers[key] = handlers

proc notifyDocumentObservers(kind: string) =
  let key = normalizeKind(kind)
  if not documentObservers.hasKey(key):
    return
  for observer in documentObservers[key]:
    try:
      observer()
    except CatchableError:
      discard

proc kindReady(kind: string): bool =
  let key = normalizeKind(kind)
  readyKinds.getOrDefault(key, false)

proc markClientReady*(kind: string) =
  let key = normalizeKind(kind)
  readyKinds[key] = true
  reopenDocumentsForClient(key)

proc usesPullDiagnostics(kind: string): bool =
  let normalized = normalizeKind(kind)
  normalized == "ruby" or normalized == "rust"

proc getRegisteredDocumentPaths*(kind: string): seq[string] =
  let normalized = normalizeKind(kind)
  for _, entry in syncedByEditorId:
    if entry.isNil:
      continue
    if normalizeKind(entry.lspKind) != normalized:
      continue
    if entry.snapshot:
      continue
    if entry.path.len == 0:
      continue
    if entry.path notin result:
      result.add(entry.path)

proc hasRegisteredDocuments*(kind: string): bool =
  let normalized = normalizeKind(kind)
  for _, entry in syncedByEditorId:
    if entry.isNil:
      continue
    if normalizeKind(entry.lspKind) != normalized:
      continue
    return true
  false

proc getActiveClient*(kind: string): JsObject =
  ## Return the active LSP client for the given language kind, or nil
  ## if the client is not connected.
  getClient(normalizeKind(kind))

proc sendLspRequestRaw(client: JsObject; methodName: cstring;
                       params: JsObject): Future[JsObject]
    {.importjs: "(function(c,m,p){ var promise = c.sendRequest(m, p); return promise; })(#, #, #)".}

proc sendLspRequest*(kind: string; methodName: cstring;
                     params: JsObject): Future[JsObject] {.async.} =
  ## Send an arbitrary LSP request to the language server for ``kind``
  ## and return the response.  Raises if the client is not connected or
  ## the server returns an error.
  let client = getClient(normalizeKind(kind))
  if client.isNil:
    raise newException(CatchableError,
      "LSP client not connected for " & kind)
  return await sendLspRequestRaw(client, methodName, params)

# NB: the bridge exposed on `window.codetracerLsp` lives directly in
# `attachLspDiagnostics` above as an inline `{.emit.}`.  Defining it as a
# separate `importjs` proc would require an awkward forward declaration
# (Nim's JS backend doesn't reorder them) and add zero value.
