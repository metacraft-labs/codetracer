## ui/editor_gutter_bridge.nim — Live, non-blocking Desktop/Web bridge wiring
## `GutterServicesVM` (VCS git diff, LSP diagnostics & quick-fix code actions,
## folding, debug marks, and configurable 4-style chrome) into both
## `SharedEditor` and `Monaco` editors (CTFEAT-M5 / GS-AREQ1..GS-AREQ3).
##
## Strictly non-blocking:
## - Git HEAD baseline reads run via Node's asynchronous `child_process.execFile`
##   with `NoIndexLockGitOptions` (`--no-optional-locks -c diff.autoRefreshIndex=false`)
##   when available (Electron desktop), never `execFileSync`; browser builds
##   degrade cleanly with zero errors.
## - LSP diagnostics stream live from `lsp_router.registerDiagnosticsObserver`,
##   and `textDocument/codeAction` queries run asynchronously with generation-
##   stamped cancellation.
## - Edits shift hunks and diagnostics immediately on the UI thread (< 0.1 ms)
##   and schedule debounced background re-diffs via `setTimeout`.

when not defined(js):
  {.error: "editor_gutter_bridge.nim requires the JS backend".}

import std/[jsffi, tables]
import isonim/core/signals

import ../lsp_router
import ../lsp_paths
import ../viewmodel/viewmodels/gutter_services_vm
import ./shared_editor
import ./shared_editor_facade

type
  EditorGutterBridge* = ref object
    editorId*: int
    filePath*: string
    normalizedPath*: string
    uri*: string
    vm*: GutterServicesVM
    sharedEd*: SharedEditor
    onMonacoRefresh*: proc() {.closure.}
    tickTimerId: int
    disposed*: bool

var
  bridgesByEditorId = initTable[int, EditorGutterBridge]()
  diagObserverInstalled = false

proc jsNowMs(): int64 {.importjs: "Date.now()@".}
proc jsSetTimeout(cb: proc(); ms: int): int {.importjs: "setTimeout(#, #)".}
proc jsClearTimeout(id: int) {.importjs: "clearTimeout(#)".}
proc jsIsNilOrUndef(v: JsObject): bool {.importjs: "(# == null)".}
proc jsIsArray(v: JsObject): bool {.importjs: "Array.isArray(#)".}
proc jsArrLen(v: JsObject): int {.importjs: "((a) => (a && a.length ? (a.length|0) : 0))(#)".}
proc jsNumVal(v: JsObject): int {.importjs: "(Number(#)|0)".}
proc jsStrVal(v: JsObject): cstring {.importjs: "((v) => (v == null ? '' : String(v)))(#)".}

proc asyncReadGitHeadBaseline(filePath: cstring;
                              onDone: proc(ok: bool; tracked: bool;
                                           text, errMsg: cstring)) {.importjs: """
  (function(filePath, onDone) {
    if (!filePath || typeof require !== 'function') {
      onDone(true, false, '', '');
      return;
    }
    var cp, pathMod, fsMod;
    try {
      cp = require('child_process');
      pathMod = require('path');
      fsMod = require('fs');
    } catch (_) {
      onDone(true, false, '', '');
      return;
    }
    var absPath = pathMod.resolve(filePath);
    var dir = pathMod.dirname(absPath);
    if (!dir || !fsMod.existsSync(dir)) {
      onDone(true, false, '', '');
      return;
    }
    var noLock = ['--no-optional-locks', '-c', 'diff.autoRefreshIndex=false'];
    cp.execFile('git', noLock.concat(['rev-parse', '--show-toplevel']),
      { cwd: dir, timeout: 4000, maxBuffer: 2 * 1024 * 1024 },
      function(err, stdout) {
        if (err || !stdout) {
          onDone(true, false, '', '');
          return;
        }
        var root = String(stdout).trim();
        if (!root) {
          onDone(true, false, '', '');
          return;
        }
        var rel = pathMod.relative(root, absPath).split(pathMod.sep).join('/');
        if (!rel || rel.indexOf('../') === 0 || rel === '..') {
          onDone(true, false, '', '');
          return;
        }
        cp.execFile('git', noLock.concat(['show', 'HEAD:' + rel]),
          { cwd: root, timeout: 5000, maxBuffer: 16 * 1024 * 1024 },
          function(err2, blobOut, stderr2) {
            if (err2) {
              // File may be untracked or staged without a HEAD commit.
              onDone(true, false, '', stderr2 ? String(stderr2) : '');
              return;
            }
            onDone(true, true, String(blobOut || ''), '');
          });
      });
  })(#, #)""".}

proc asyncRequestLspCodeActions(kind, uri: cstring; line0: int;
                                onDone: proc(ok: bool; arr: JsObject)) {.importjs: """
  (function(kind, uri, line0, onDone) {
    try {
      if (!kind || !uri) { onDone(false, null); return; }
      var cli = globalThis.codetracerLspClients && globalThis.codetracerLspClients[kind];
      var caps = cli && cli.initializeResult && cli.initializeResult.capabilities;
      if (!cli || !caps || !caps.codeActionProvider ||
          !(globalThis.codetracerLsp && globalThis.codetracerLsp.sendRequest)) {
        onDone(false, null);
        return;
      }
      var params = {
        textDocument: { uri: uri },
        range: {
          start: { line: Math.max(0, line0), character: 0 },
          end: { line: Math.max(0, line0), character: 1000 }
        },
        context: { diagnostics: [] }
      };
      var pr = globalThis.codetracerLsp.sendRequest(kind, 'textDocument/codeAction', params);
      if (pr && typeof pr.then === 'function') {
        pr.then(function(res) { onDone(true, res); },
                function() { onDone(false, null); });
      } else {
        onDone(false, null);
      }
    } catch (_) {
      onDone(false, null);
    }
  })(#, #, #, #)""".}

proc parseJsDiagnostics(diagArr: JsObject): seq[LspDiagnosticItem] =
  if jsIsNilOrUndef(diagArr) or not jsIsArray(diagArr):
    return @[]
  let n = jsArrLen(diagArr)
  for i in 0 ..< n:
    let d = diagArr[i]
    if jsIsNilOrUndef(d): continue
    let rng = d["range"]
    if jsIsNilOrUndef(rng) or jsIsNilOrUndef(rng["start"]): continue
    let st = rng["start"]
    let en = rng["end"]
    let line1 = jsNumVal(st["line"]) + 1
    let col1 = jsNumVal(st["character"]) + 1
    let endLine1 = if not jsIsNilOrUndef(en): jsNumVal(en["line"]) + 1 else: line1
    let endCol1 = if not jsIsNilOrUndef(en): jsNumVal(en["character"]) + 1 else: col1 + 1
    let sevInt = if not jsIsNilOrUndef(d["severity"]): jsNumVal(d["severity"]) else: 1
    let sev = case sevInt
              of 1: ldsError
              of 2: ldsWarning
              of 3: ldsInformation
              else: ldsHint
    let msg = $jsStrVal(d["message"])
    let src = $jsStrVal(d["source"])
    let code = $jsStrVal(d["code"])
    result.add LspDiagnosticItem(
      line1: line1,
      col1: col1,
      endLine1: endLine1,
      endCol1: endCol1,
      severity: sev,
      message: msg,
      source: src,
      code: code
    )

proc parseJsCodeActions(arr: JsObject; line1: int): seq[LspCodeActionItem] =
  if jsIsNilOrUndef(arr) or not jsIsArray(arr):
    return @[]
  let n = jsArrLen(arr)
  for i in 0 ..< n:
    let item = arr[i]
    if jsIsNilOrUndef(item): continue
    let title = $jsStrVal(item["title"])
    if title.len == 0: continue
    let kind = $jsStrVal(item["kind"])
    let pref = not jsIsNilOrUndef(item["isPreferred"]) and item["isPreferred"].to(bool)
    result.add LspCodeActionItem(
      title: title,
      kind: if kind.len > 0: kind else: "quickfix",
      line1: line1,
      isPreferred: pref
    )

proc ensureDiagnosticsObserver() =
  if diagObserverInstalled: return
  diagObserverInstalled = true
  registerDiagnosticsObserver(proc(path, uri: string; version: uint64; diagnostics: JsObject) =
    let items = parseJsDiagnostics(diagnostics)
    for _, b in bridgesByEditorId:
      if b.isNil or b.disposed: continue
      if (path.len > 0 and b.normalizedPath == path) or
         (uri.len > 0 and b.uri == uri):
        discard b.vm.lsp.applyPublishedDiagnostics(b.uri, version, items)
  )

proc pushSnapshotToView(b: EditorGutterBridge) =
  if b.isNil or b.disposed or b.vm.isNil: return
  let snap = b.vm.viewportSnapshot(1, max(1, b.vm.lineCount))
  if not b.sharedEd.isNil:
    b.sharedEd.applyGutterSnapshot(snap)
  elif not b.onMonacoRefresh.isNil:
    b.onMonacoRefresh()

proc scheduleTick(b: EditorGutterBridge; delayMs: int) =
  if b.isNil or b.disposed: return
  if b.tickTimerId != 0:
    jsClearTimeout(b.tickTimerId)
    b.tickTimerId = 0
  let bridge = b
  b.tickTimerId = jsSetTimeout(proc() =
    if bridge.isNil or bridge.disposed: return
    bridge.tickTimerId = 0
    bridge.vm.tick(jsNowMs())
  , max(1, delayMs))

proc attachEditorGutterBridge*(editorId: int; filePath, initialText: string;
                               chrome: EditorChromeSettings;
                               editorJs: JsObject;
                               onMonacoRefresh: proc() {.closure.} = nil): EditorGutterBridge =
  ## Create and attach a live, non-blocking `GutterServicesVM` bridge for an
  ## editor instance (`SharedEditor` facade or `Monaco`).
  ensureDiagnosticsObserver()
  if bridgesByEditorId.hasKey(editorId):
    let old = bridgesByEditorId[editorId]
    if not old.isNil:
      old.disposed = true
      if old.tickTimerId != 0:
        jsClearTimeout(old.tickTimerId)
  let normPath = normalizePathString(filePath)
  let uri = if normPath.len > 0: toFileUri(normPath) else: "file://" & filePath
  let sharedEd = sharedEditorOfFacade(editorJs)

  var bridge: EditorGutterBridge

  let vcsProvider: VcsDiffProvider = proc(req: VcsDiffRequest; onDone: VcsDiffCallback) =
    if not req.needBaseline and not bridge.isNil and bridge.vm.vcs.hasBaseline:
      # Recompute incrementally against cached HEAD lines asynchronously on next turn.
      let baseLines = bridge.vm.vcs.baselineLines
      let curLines = splitDocumentLines(req.currentText)
      let hunks = computeLineDiffHunks(baseLines, curLines)
      discard jsSetTimeout(proc() =
        onDone(VcsDiffResponse(
          filePath: req.filePath,
          documentVersion: req.documentVersion,
          kind: vdrHunks,
          hunks: hunks
        ))
      , 0)
      return
    asyncReadGitHeadBaseline(cstring(req.filePath),
      proc(ok, tracked: bool; text, errMsg: cstring) =
        if not ok:
          onDone(VcsDiffResponse(
            filePath: req.filePath,
            documentVersion: req.documentVersion,
            kind: vdrError,
            errorMessage: $errMsg
          ))
        elif not tracked:
          onDone(VcsDiffResponse(
            filePath: req.filePath,
            documentVersion: req.documentVersion,
            kind: vdrNotTracked
          ))
        else:
          onDone(VcsDiffResponse(
            filePath: req.filePath,
            documentVersion: req.documentVersion,
            kind: vdrBaselineText,
            baselineText: $text
          ))
    )

  let edId = editorId
  let lspProvider = LspGutterProvider(
    requestCodeActions: proc(req: LspCodeActionRequest; onDone: LspCodeActionCallback) =
      # Lazy codeAction: only query the language server for lines carrying
      # diagnostics so clean lines generate zero extra LSP traffic.
      if req.diagnostics.len == 0 and
         (bridge.isNil or bridge.vm.lsp.diagnosticKindAt(req.line1) == gdkNone):
        return
      let (kind, docUri) = lspDocumentOf(edId)
      if kind.len == 0 or docUri.len == 0:
        return
      asyncRequestLspCodeActions(cstring(kind), cstring(docUri), req.line1 - 1,
        proc(ok: bool; arr: JsObject) =
          onDone(LspCodeActionReply(
            requestId: req.requestId,
            uri: req.uri,
            documentVersion: req.documentVersion,
            line1: req.line1,
            ok: ok,
            actions: if ok: parseJsCodeActions(arr, req.line1) else: @[]
          ))
      )
  )

  let vm = createGutterServicesVM(
    vcsProvider = vcsProvider,
    lspProvider = lspProvider,
    initialChrome = chrome
  )
  bridge = EditorGutterBridge(
    editorId: editorId,
    filePath: filePath,
    normalizedPath: normPath,
    uri: uri,
    vm: vm,
    sharedEd: sharedEd,
    onMonacoRefresh: onMonacoRefresh
  )
  vm.onSnapshotChanged = proc(ver: uint64) =
    discard ver
    bridge.pushSnapshotToView()

  bridgesByEditorId[editorId] = bridge
  let now = jsNowMs()
  vm.openDocument(filePath, uri, initialText, now)
  # Kick off initial async HEAD baseline fetch right away without blocking.
  bridge.scheduleTick(1)
  bridge

proc gutterBridgeFor*(editorId: int): EditorGutterBridge =
  bridgesByEditorId.getOrDefault(editorId, nil)

proc notifyEditorGutterEdit*(editorId: int; newText: string;
                             editStartLine, oldEndLine, newEndLine: int) =
  let b = bridgesByEditorId.getOrDefault(editorId, nil)
  if b.isNil or b.disposed: return
  let now = jsNowMs()
  b.vm.applyEdit(newText, editStartLine, oldEndLine, newEndLine, now)
  b.scheduleTick(int(b.vm.vcs.debounceMs) + 5)

proc notifyEditorGutterCursor*(editorId: int; line1: int) =
  let b = bridgesByEditorId.getOrDefault(editorId, nil)
  if b.isNil or b.disposed: return
  b.vm.setCursorLine(line1, jsNowMs())
  b.scheduleTick(85)

proc notifyEditorGutterExecutionLine*(editorId: int; line1: int) =
  let b = bridgesByEditorId.getOrDefault(editorId, nil)
  if b.isNil or b.disposed: return
  b.vm.setExecutionLine(line1)

proc notifyEditorGutterChrome*(editorId: int; chrome: EditorChromeSettings) =
  let b = bridgesByEditorId.getOrDefault(editorId, nil)
  if b.isNil or b.disposed: return
  b.vm.setChromeSettings(chrome)

proc detachEditorGutterBridge*(editorId: int) =
  if not bridgesByEditorId.hasKey(editorId): return
  let b = bridgesByEditorId[editorId]
  if not b.isNil:
    b.disposed = true
    if b.tickTimerId != 0:
      jsClearTimeout(b.tickTimerId)
      b.tickTimerId = 0
  bridgesByEditorId.del(editorId)

proc liveVcsKindAt*(editorId, line1: int): string =
  let b = bridgesByEditorId.getOrDefault(editorId, nil)
  if b.isNil or b.disposed or not b.vm.chromeSettings.val.gutter.showGitChanges:
    return ""
  b.vm.vcs.changeKindAt(line1).toVcsKindStr

proc liveDiagKindAt*(editorId, line1: int): string =
  let b = bridgesByEditorId.getOrDefault(editorId, nil)
  if b.isNil or b.disposed or not b.vm.chromeSettings.val.gutter.showDiagnostics:
    return ""
  let dk = b.vm.lsp.diagnosticKindAt(line1)
  if dk == gdkNone: "" else: $dk

proc liveGutterStyleOf*(editorId: int; fallback = gsRail): GutterStyle =
  let b = bridgesByEditorId.getOrDefault(editorId, nil)
  if b.isNil or b.disposed: return fallback
  b.vm.chromeSettings.val.gutter.style
