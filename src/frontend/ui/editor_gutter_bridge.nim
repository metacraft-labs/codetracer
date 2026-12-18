## ui/editor_gutter_bridge.nim — Live, non-blocking Desktop/Web bridge wiring
## `GutterServicesVM` (VCS git diff, LSP diagnostics & quick-fix code actions,
## debug marks, and the configurable 4-style chrome) into both `SharedEditor`
## and `Monaco` editors (CTFEAT-M5 / GS-AREQ1..GS-AREQ3).
##
## WHAT A KEYSTROKE COSTS. The bridge listens to the editor's own content and
## cursor events. A content change hands the VM every change's line range
## (`applyEdits`, multi-cursor and replace-all included) and the model's
## version id; it does NOT read the buffer. Marks shift in O(hunks +
## diagnostics), and the view is told at most once per animation frame, for
## the lines on screen only.
##
## WHEN WORK RUNS. One timer (`GutterTickScheduler`) is always armed for the
## VM's earliest deadline — the VCS debounce, the LSP code-action debounce, a
## held version-less diagnostics batch — and re-armed after every tick, edit,
## cursor move and provider answer, so a debounce can never be lost to a later
## event re-arming a single fixed-delay timer.
##
## WHERE THE DIFF RUNS. Off the renderer thread: the HEAD text is read by
## Node's asynchronous `child_process.execFile` (`git` with the shared
## `noIndexLockGitArgs` options: no index lock, no fsmonitor hook), handed to
## the diff worker once per read (`js_gutter_diff_worker`), and every debounced
## re-diff sends the editor model's current text (read then, as a JS string)
## to that worker, which answers with the hunks. One baseline read in flight
## per editor; it is re-read when older than the service's
## `baselineMaxAgeMs`, and at once when the window regains focus or a VCS
## refresh runs (`invalidateEditorGutterBaselines`).
##
## SETTINGS. The editor's chrome (gutter style and toggles) is the
## configuration's: the bridge reads it from the config the editor has and
## re-reads it when that object changes (a reload) or when
## `refreshEditorGutterChrome` is called (a live settings change), and never
## writes the VM's copy over the editor's own.
##
## STALE DIAGNOSTICS. lsp_router syncs the server with Monaco's
## `model.getVersionId()`; the bridge stamps that id on the LSP service at
## every edit (`useExternalVersions`), so a server's version is compared with
## the clock it was sent.

when not defined(js):
  {.error: "editor_gutter_bridge.nim requires the JS backend".}

import std/[jsffi, tables]
import isonim/core/signals

import ../types
import ../lsp_router
import ../lsp_paths
import ../viewmodel/viewmodels/gutter_services_vm
import ../viewmodel/viewmodels/gutter_tick_scheduler
import ../viewmodel/viewmodels/editor_diagnostics
import ../viewmodel/host/js_gutter_diff_worker
from ../viewmodel/platform/vcs import noIndexLockGitArgs
import ./editor_chrome
import ./shared_editor
import ./shared_editor_facade

type
  EditorGutterBridge* = ref object
    editorId*: int
    filePath*: string
    normalizedPath*: string
    uri*: string
    vm*: GutterServicesVM
    scheduler*: GutterTickScheduler
    sharedEd*: SharedEditor
    editorJs: JsObject
      ## Monaco, or the SharedEditor facade (which mirrors Monaco's API).
    onMonacoRefresh*: proc() {.closure.}
    configOf: proc(): Config {.closure.}
    lastConfig: Config
    baselineGen: int
      ## Generation of the HEAD text the diff worker holds for this editor.
    framePending: bool
    lastVisibleDigest: int
    pushedVcsVersion: int
    pushedLspVersion: int
    pushedFirst, pushedLast: int
    subscriptions: seq[JsObject]
      ## The editor event subscriptions (`IDisposable`s), disposed on detach.
    pushes*: int
      ## Snapshots delivered to the view (headless verification).
    disposed*: bool

  GutterBaselineDone* = proc(ok, tracked: bool; text, errMsg: cstring) {.closure.}
  GutterBaselineReader* = proc(filePath: string; onDone: GutterBaselineDone) {.closure.}
    ## Reads the HEAD text of a file, asynchronously.

var
  gutterBaselineReader*: GutterBaselineReader = nil
    ## Where the HEAD text comes from: nil is git through Node's
    ## `child_process` (Electron). A host with no git of its own — the Web
    ## build serving a remote workspace, or a browser test page — sets its
    ## reader here; every other part of the bridge is the same.
  bridgesByEditorId = initTable[int, EditorGutterBridge]()
  diagObserverInstalled = false
  focusListenerInstalled = false
  diffClient: GutterDiffClient = nil

proc jsNowMs(): int64 {.importjs: "BigInt(Date.now())@".}
proc jsSetTimeout(cb: proc() {.closure.}; ms: int): int {.importjs: "setTimeout(#, #)".}
proc jsClearTimeout(id: int) {.importjs: "clearTimeout(#)".}
proc jsRequestFrame(cb: proc() {.closure.}) {.importjs: """
  ((cb) => (typeof requestAnimationFrame === 'function'
             ? requestAnimationFrame(function() { cb(); })
             : setTimeout(cb, 16)))(#)""".}
proc jsIsNilOrUndef(v: JsObject): bool {.importjs: "(# == null)".}
proc jsIsArray(v: JsObject): bool {.importjs: "Array.isArray(#)".}
proc jsArrLen(v: JsObject): int {.importjs: "((a) => (a && a.length ? (a.length|0) : 0))(#)".}
proc jsNumVal(v: JsObject): int {.importjs: "(Number(#)|0)".}
proc jsStrVal(v: JsObject): cstring {.importjs: "((v) => (v == null ? '' : String(v)))(#)".}
proc jsDispose(d: JsObject) {.importjs: "((d) => { try { if (d && d.dispose) d.dispose(); } catch (_) {} })(#)".}
proc modelValue(ed: JsObject): cstring {.importjs: """
  ((ed) => { try { var m = ed && ed.getModel && ed.getModel();
                   return m ? String(m.getValue()) : ''; } catch (_) { return ''; } })(#)""".}
proc modelVersionId(ed: JsObject): int {.importjs: """
  ((ed) => { try { var m = ed && ed.getModel && ed.getModel();
                   return m && m.getVersionId ? (m.getVersionId()|0) : 0; } catch (_) { return 0; } })(#)""".}
proc modelLineCount(ed: JsObject): int {.importjs: """
  ((ed) => { try { var m = ed && ed.getModel && ed.getModel();
                   return m && m.getLineCount ? (m.getLineCount()|0) : 1; } catch (_) { return 1; } })(#)""".}
proc visibleRangeOf(ed: JsObject): JsObject {.importjs: """
  ((ed) => { try { var r = ed && ed.getVisibleRanges && ed.getVisibleRanges();
                   if (!r || !r.length) return null;
                   return [r[0].startLineNumber|0, r[r.length - 1].endLineNumber|0]; }
             catch (_) { return null; } })(#)""".}
proc subscribe(ed: JsObject; event: cstring; cb: proc(ev: JsObject) {.closure.}): JsObject {.importjs: """
  ((ed, name, cb) => { try { if (ed && typeof ed[name] === 'function')
                               return ed[name](function(ev) { cb(ev); });
                         } catch (_) {} return null; })(#, #, #)""".}
proc changesOf(ev: JsObject): JsObject {.importjs: """
  ((ev) => { var out = []; var cs = ev && ev.changes;
             if (!cs) return out;
             for (var i = 0; i < cs.length; i++) {
               var c = cs[i], r = c.range || {};
               var s = r.startLineNumber || 1, e = r.endLineNumber || s;
               var nl = 0, t = String(c.text || '');
               for (var j = 0; j < t.length; j++) if (t.charCodeAt(j) === 10) nl++;
               out.push([s, e, s + nl]);
             }
             return out; })(#)""".}
proc intAt(a: JsObject; i, j: int): int {.importjs: "(#[#][#]|0)".}
proc cursorLineOf(ev: JsObject): int {.importjs: "((ev) => (ev && ev.position && ev.position.lineNumber) | 0)(#)".}
proc installWindowFocus(cb: proc() {.closure.}) {.importjs: """
  ((cb) => { try { if (typeof window !== 'undefined' && window.addEventListener)
                     window.addEventListener('focus', function() { cb(); }); } catch (_) {} })(#)""".}

proc asyncReadGitHeadBaseline(filePath: cstring; lockArgs: JsObject;
                              onDone: proc(ok: bool; tracked: bool;
                                           text, errMsg: cstring)) {.importjs: """
  (function(filePath, lockArgs, onDone) {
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
    // `realpath` so the path agrees with `--show-toplevel`, which git
    // resolves through symlinks (macOS `/var` is `/private/var`).
    fsMod.realpath(pathMod.resolve(filePath), function(rpErr, absPath) {
      if (rpErr || !absPath) {
        onDone(true, false, '', '');
        return;
      }
      var dir = pathMod.dirname(absPath);
      cp.execFile('git', lockArgs.concat(['rev-parse', '--show-toplevel']),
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
          cp.execFile('git', lockArgs.concat(['show', 'HEAD:' + rel]),
            { cwd: root, timeout: 5000, maxBuffer: 64 * 1024 * 1024 },
            function(err2, blobOut, stderr2) {
              if (err2) {
                // Untracked, or no HEAD commit yet: no marks, not an error.
                onDone(true, false, '', stderr2 ? String(stderr2) : '');
                return;
              }
              onDone(true, true, String(blobOut || ''), '');
            });
        });
    });
  })(#, #, #)""".}

proc lockArgsJs(): JsObject =
  ## `platform/vcs.noIndexLockGitArgs` as a JS array, so the Electron reader
  ## starts every git argv with the shared options (no index lock, no
  ## fsmonitor hook) rather than its own spelling of them.
  result = newJsObject()
  {.emit: [result, " = [];"].}
  for a in noIndexLockGitArgs([]):
    let c = cstring(a)
    {.emit: [result, ".push(", c, ");"].}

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
    result.add LspDiagnosticItem(
      line1: line1,
      col1: col1,
      endLine1: endLine1,
      endCol1: endCol1,
      severity: sev,
      message: $jsStrVal(d["message"]),
      source: $jsStrVal(d["source"]),
      code: $jsStrVal(d["code"])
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

# ---------------------------------------------------------------------------
# Settings: the configuration's, never overwritten by the VM
# ---------------------------------------------------------------------------

proc syncChrome(b: EditorGutterBridge; force = false) =
  ## Read the gutter settings from the editor's configuration when it is a
  ## different object than last time (a reload) or `force`, and hand them to
  ## the VM only when they differ.
  if b.isNil or b.disposed or b.configOf.isNil: return
  let cfg = b.configOf()
  if not force and cfg == b.lastConfig: return
  b.lastConfig = cfg
  let settings = chromeSettingsOfConfig(cfg).settings.normalized
  if settings != b.vm.chromeSettings.val:
    b.vm.setChromeSettings(settings)

# ---------------------------------------------------------------------------
# The view: visible lines only, once per frame
# ---------------------------------------------------------------------------

proc visibleLines(b: EditorGutterBridge): tuple[first, last: int] =
  let r = visibleRangeOf(b.editorJs)
  if jsIsNilOrUndef(r):
    return (b.vm.viewportFirstLine, b.vm.viewportLastLine)
  let first = max(1, jsNumVal(r[0]))
  (first, max(first, jsNumVal(r[1])))

proc visibleDigest(b: EditorGutterBridge; first, last: int): int =
  ## What the gutter shows on the visible lines, hashed in
  ## O(visible · log hunks): the Monaco view redraws its line numbers only
  ## when this moved.
  let chrome = b.vm.chromeSettings.val
  var h = 17
  h = h * 31 + ord(chrome.gutter.style)
  h = h * 31 + first
  h = h * 31 + last
  for ln in first .. last:
    let v = if chrome.gutter.showGitChanges: ord(b.vm.vcs.changeKindAt(ln)) else: 0
    let d = if chrome.gutter.showDiagnostics: ord(b.vm.lsp.diagnosticKindAt(ln)) else: 0
    if v != 0 or d != 0:
      h = (h * 31 + ln * 8 + v * 2 + d) and 0x3FFFFFFF
  h

proc pushNow(b: EditorGutterBridge) =
  b.framePending = false
  if b.isNil or b.disposed or b.vm.isNil: return
  let (first, last) = b.visibleLines()
  b.vm.setViewport(first, last)
  if not b.sharedEd.isNil:
    # The marks tables are copied only when the VM's marks moved (they hold
    # changed lines and diagnostics, never the whole file); tooltips only for
    # the visible lines.
    let chrome = b.vm.chromeSettings.val
    var changed = false
    if b.vm.vcs.marksVersion != b.pushedVcsVersion:
      b.pushedVcsVersion = b.vm.vcs.marksVersion
      b.vm.vcs.ensureLineMarks()
      changed = true
    if b.vm.lsp.marksVersion != b.pushedLspVersion:
      b.pushedLspVersion = b.vm.lsp.marksVersion
      changed = true
    if first != b.pushedFirst or last != b.pushedLast:
      b.pushedFirst = first
      b.pushedLast = last
      changed = true
    if changed:
      var tips = initTable[int, string]()
      if chrome.gutter.showDiagnostics:
        for ln in first .. last:
          if b.vm.lsp.diagnosticKindAt(ln) != gdkNone or b.vm.lsp.hasQuickFixAt(ln):
            let t = b.vm.lsp.tooltipAt(ln)
            if t.len > 0: tips[ln] = t
      b.sharedEd.applyGutterLive(
        (if chrome.gutter.showGitChanges: b.vm.vcs.lineMarks
         else: initTable[int, OverviewMarkerKind]()),
        (if chrome.gutter.showDiagnostics: b.vm.lsp.lineMarks
         else: initTable[int, GutterDiagnosticKind]()),
        tips)
      inc b.pushes
  elif not b.onMonacoRefresh.isNil:
    let digest = b.visibleDigest(first, last)
    if digest != b.lastVisibleDigest:
      b.lastVisibleDigest = digest
      inc b.pushes
      b.onMonacoRefresh()

proc requestPush(b: EditorGutterBridge) =
  ## Deliver the gutter to the view at the next animation frame, once however
  ## many changes arrive before it.
  if b.isNil or b.disposed or b.framePending: return
  b.framePending = true
  let bridge = b
  jsRequestFrame(proc() = bridge.pushNow())

# ---------------------------------------------------------------------------
# Providers
# ---------------------------------------------------------------------------

proc ensureDiffClient(): GutterDiffClient =
  if diffClient.isNil:
    diffClient = newGutterDiffClient()
  diffClient

proc diffKey(b: EditorGutterBridge): string = $b.editorId

proc diffRunsOffThread*(): bool =
  ## Whether the gutter's diffs run in a Web Worker in this renderer (false
  ## before the first diff, and where the platform has no Worker).
  not diffClient.isNil and diffClient.offThread

proc vcsProviderFor(b: EditorGutterBridge): VcsDiffProvider =
  ## Git reads asynchronous, the diff in the worker; the editor's text read
  ## when the request goes out, as a JS string.
  let bridge = b
  proc runDiff(req: VcsDiffRequest; onDone: VcsDiffCallback; refreshed: bool) =
    let client = ensureDiffClient()
    client.diff(bridge.diffKey, bridge.baselineGen, modelValue(bridge.editorJs),
                req.visible, proc(answer: GutterDiffAnswer) =
      if bridge.disposed: return
      if answer.ok:
        onDone(VcsDiffResponse(filePath: req.filePath,
                               documentVersion: req.documentVersion,
                               kind: vdrHunks, hunks: answer.hunks,
                               baselineRefreshed: refreshed))
      else:
        # Superseded, missing (the worker lost the baseline) or failed: the
        # request is answered so the slot frees, and a missing baseline is
        # read again on the next request.
        if answer.missing:
          bridge.vm.vcs.baselineStale = true
        onDone(VcsDiffResponse(filePath: req.filePath,
                               documentVersion: req.documentVersion,
                               kind: vdrError,
                               errorMessage: (if answer.superseded: "superseded"
                                              elif answer.missing: "baseline re-read"
                                              else: answer.error)))
      bridge.scheduler.arm()
      bridge.requestPush())
  result = proc(req: VcsDiffRequest; onDone: VcsDiffCallback) =
    if bridge.disposed: return
    if not req.needBaseline:
      runDiff(req, onDone, refreshed = false)
      return
    let readBaseline: GutterBaselineReader =
      if not gutterBaselineReader.isNil: gutterBaselineReader
      else:
        proc(filePath: string; onDone: GutterBaselineDone) =
          asyncReadGitHeadBaseline(cstring(filePath), lockArgsJs(), onDone)
    readBaseline(req.filePath,
      proc(ok, tracked: bool; text, errMsg: cstring) =
        if bridge.disposed: return
        if not ok:
          onDone(VcsDiffResponse(filePath: req.filePath,
                                 documentVersion: req.documentVersion,
                                 kind: vdrError, errorMessage: $errMsg))
        elif not tracked:
          ensureDiffClient().dropBaseline(bridge.diffKey)
          onDone(VcsDiffResponse(filePath: req.filePath,
                                 documentVersion: req.documentVersion,
                                 kind: vdrNotTracked))
        else:
          inc bridge.baselineGen
          ensureDiffClient().setBaseline(bridge.diffKey, bridge.baselineGen, text)
          runDiff(req, onDone, refreshed = true)
          return
        bridge.scheduler.arm()
        bridge.requestPush())

proc lspProviderFor(b: EditorGutterBridge): LspGutterProvider =
  let bridge = b
  LspGutterProvider(
    requestCodeActions: proc(req: LspCodeActionRequest; onDone: LspCodeActionCallback) =
      # Lazy codeAction: only query the language server for lines carrying
      # diagnostics so clean lines generate zero extra LSP traffic.
      if req.diagnostics.len == 0 and
         bridge.vm.lsp.diagnosticKindAt(req.line1) == gdkNone:
        return
      let (kind, docUri) = lspDocumentOf(bridge.editorId)
      if kind.len == 0 or docUri.len == 0:
        return
      asyncRequestLspCodeActions(cstring(kind), cstring(docUri), req.line1 - 1,
        proc(ok: bool; arr: JsObject) =
          if bridge.disposed: return
          onDone(LspCodeActionReply(
            requestId: req.requestId,
            uri: req.uri,
            documentVersion: req.documentVersion,
            line1: req.line1,
            ok: ok,
            actions: if ok: parseJsCodeActions(arr, req.line1) else: @[]
          ))
          bridge.scheduler.arm()
          bridge.requestPush())
  )

# ---------------------------------------------------------------------------
# Window-wide listeners
# ---------------------------------------------------------------------------

proc invalidateEditorGutterBaselines*() =
  ## HEAD may have moved (the window regained focus, a VCS refresh, a commit
  ## or checkout from the VCS pane): every editor re-reads it now.
  let now = jsNowMs()
  for _, b in bridgesByEditorId:
    if b.isNil or b.disposed: continue
    b.vm.invalidateVcsBaseline(now)
    b.scheduler.arm()

proc refreshEditorGutterChrome*() =
  ## A settings change: every editor's gutter re-reads its configuration.
  for _, b in bridgesByEditorId:
    if b.isNil or b.disposed: continue
    b.syncChrome(force = true)
    b.requestPush()

proc ensureWindowListeners() =
  if not diagObserverInstalled:
    diagObserverInstalled = true
    registerDiagnosticsObserver(proc(path, uri: string; version: uint64;
                                     diagnostics: JsObject) =
      let items = parseJsDiagnostics(diagnostics)
      let now = jsNowMs()
      for _, b in bridgesByEditorId:
        if b.isNil or b.disposed: continue
        if (path.len > 0 and b.normalizedPath == path) or
           (uri.len > 0 and b.uri == uri):
          discard b.vm.lsp.applyPublishedDiagnostics(b.uri, version, items, now)
          b.scheduler.arm()
          b.requestPush()
    )
  if not focusListenerInstalled:
    focusListenerInstalled = true
    installWindowFocus(proc() = invalidateEditorGutterBaselines())

# ---------------------------------------------------------------------------
# Editor events
# ---------------------------------------------------------------------------

proc onContentChanged(b: EditorGutterBridge; ev: JsObject) =
  if b.disposed: return
  let raw = changesOf(ev)
  var ranges: seq[GutterEditRange] = @[]
  for i in 0 ..< jsArrLen(raw):
    ranges.add GutterEditRange(startLine1: intAt(raw, i, 0),
                               oldEndLine1: intAt(raw, i, 1),
                               newEndLine1: intAt(raw, i, 2))
  let now = jsNowMs()
  b.vm.lsp.externalVersion = uint64(max(0, modelVersionId(b.editorJs)))
  b.vm.applyEdits(ranges, now)
  b.vm.lineCount = max(1, modelLineCount(b.editorJs))
  b.scheduler.arm()

proc onCursorChanged(b: EditorGutterBridge; ev: JsObject) =
  if b.disposed: return
  let ln = cursorLineOf(ev)
  if ln >= 1:
    b.vm.setCursorLine(ln, jsNowMs())
    b.scheduler.arm()

proc detachEditorGutterBridge*(editorId: int)

proc attachEditorGutterBridge*(editorId: int; filePath: string;
                               configOf: proc(): Config {.closure.};
                               editorJs: JsObject;
                               onMonacoRefresh: proc() {.closure.} = nil): EditorGutterBridge =
  ## Create and attach a live, non-blocking `GutterServicesVM` bridge for an
  ## editor instance (`SharedEditor` facade or `Monaco`). `configOf` answers
  ## the configuration the editor's settings come from.
  ensureWindowListeners()
  if bridgesByEditorId.hasKey(editorId):
    detachEditorGutterBridge(editorId)
  let normPath = normalizePathString(filePath)
  let uri = if normPath.len > 0: toFileUri(normPath) else: "file://" & filePath
  var bridge = EditorGutterBridge(
    editorId: editorId,
    filePath: filePath,
    normalizedPath: normPath,
    uri: uri,
    sharedEd: sharedEditorOfFacade(editorJs),
    editorJs: editorJs,
    onMonacoRefresh: onMonacoRefresh,
    configOf: configOf,
    pushedVcsVersion: -1,
    pushedLspVersion: -1,
    lastVisibleDigest: -1)
  let initialChrome =
    if configOf.isNil: DefaultEditorChromeSettings
    else: chromeSettingsOfConfig(configOf()).settings
  bridge.lastConfig = if configOf.isNil: nil else: configOf()
  let vm = createGutterServicesVM(
    vcsProvider = bridge.vcsProviderFor(),
    lspProvider = bridge.lspProviderFor(),
    initialChrome = initialChrome)
  # Monaco folds with its own engine and the VM never holds this editor's
  # text: no rescan over text it does not have.
  vm.foldingFromText = false
  vm.lsp.useExternalVersions = true
  vm.lsp.externalVersion = uint64(max(0, modelVersionId(editorJs)))
  bridge.vm = vm
  bridge.scheduler = newGutterTickScheduler(vm,
    proc(cb: proc() {.closure.}; delayMs: int): int = jsSetTimeout(cb, delayMs),
    proc(handle: int) = jsClearTimeout(handle),
    proc(): int64 = jsNowMs())
  let b = bridge
  bridge.scheduler.beforeTick = proc() = b.syncChrome()
  bridge.scheduler.afterTick = proc() = b.requestPush()
  vm.onSnapshotChanged = proc(ver: uint64) =
    discard ver
    b.requestPush()
  bridge.subscriptions.add subscribe(editorJs, "onDidChangeModelContent",
                                     proc(ev: JsObject) = b.onContentChanged(ev))
  bridge.subscriptions.add subscribe(editorJs, "onDidChangeCursorPosition",
                                     proc(ev: JsObject) = b.onCursorChanged(ev))
  bridge.subscriptions.add subscribe(editorJs, "onDidScrollChange",
                                     proc(ev: JsObject) = b.requestPush())
  bridgesByEditorId[editorId] = bridge
  vm.openDocument(filePath, uri, "", jsNowMs(),
                  lineCount = modelLineCount(editorJs))
  # The first HEAD read goes out on the first tick, now.
  bridge.scheduler.arm()
  bridge

proc gutterBridgeFor*(editorId: int): EditorGutterBridge =
  bridgesByEditorId.getOrDefault(editorId, nil)

proc notifyEditorGutterExecutionLine*(editorId: int; line1: int) =
  ## The replay's execution line in this editor (0 or less: none).
  let b = bridgesByEditorId.getOrDefault(editorId, nil)
  if b.isNil or b.disposed: return
  b.vm.setExecutionLine(max(0, line1))

proc notifyEditorGutterBuildDiagnostics*(editorId: int;
                                         diags: seq[EditorDiagnostic]) =
  ## The last build's diagnostics for this editor's file (the Problems pane's
  ## rows), merged with the language server's (GS-AREQ2).
  let b = bridgesByEditorId.getOrDefault(editorId, nil)
  if b.isNil or b.disposed: return
  if b.vm.lsp.buildDiagnostics != diags:
    b.vm.setBuildDiagnostics(diags)

proc detachEditorGutterBridge*(editorId: int) =
  if not bridgesByEditorId.hasKey(editorId): return
  let b = bridgesByEditorId[editorId]
  bridgesByEditorId.del(editorId)
  if b.isNil: return
  b.disposed = true
  if not b.scheduler.isNil:
    b.scheduler.dispose()
  for d in b.subscriptions:
    jsDispose(d)
  b.subscriptions.setLen(0)
  if not diffClient.isNil:
    diffClient.dropBaseline(b.diffKey)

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

proc editorGutterStyle*(editorId: int; config: Config): GutterStyle =
  ## The gutter style an editor draws: its configuration's, read through the
  ## bridge's copy (re-read when the configuration object changed) so a
  ## per-line callback does not parse the configuration again.
  let b = bridgesByEditorId.getOrDefault(editorId, nil)
  if b.isNil or b.disposed:
    return chromeSettingsOfConfig(config).settings.normalized.gutter.style
  b.syncChrome()
  b.vm.chromeSettings.val.gutter.style
