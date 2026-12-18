## viewmodel/host/native_gutter_host.nim — the live editor gutter for the
## native front-ends (GPUI and the terminal): one `GutterServicesVM` per open
## document, fed by the off-thread git worker and real stdio language
## servers, and read back as viewport-bounded `GutterSnapshot`s
## (CTFEAT-M5 / GS-AREQ1..GS-AREQ3).
##
## ONE HOST, TWO FRONT-ENDS. GPUI's window loop and the terminal's input loop
## differ in everything except what this needs from them: "here is the text
## of the document on screen and its version", "draw this snapshot", and a
## loop that calls `tick` again by `nextWakeMs`. So the services are wired
## once, here, and each front-end only adapts its own document and timer to
## that (`gpui/main.nim`, `tui/host/gutter_source.nim`).
##
## WHAT IS WIRED
## - VCS: `VcsGutterWorker` (git on its own thread, latest-wins per file, the
##   visible document first) behind every document's `VcsGutterService`.
## - LSP: one `NativeLspGutterClient` per server kind (the Desktop's three:
##   rust-analyzer, ruby-lsp, nimlangserver, with the Desktop's `CODETRACER_*`
##   command overrides), started lazily for the first document of its kind
##   when the command exists. Diagnostics are pushed (`publishDiagnostics`);
##   a debounced `didOpen`/`didChange` is the service's "request". A crashed
##   server is restarted with backoff (1 s, 2 s, 4 s, then given up on).
## - Build diagnostics (`setBuildDiagnostics`), the execution line
##   (`setExecutionLine`) and the editor chrome settings (`setChrome`,
##   `refreshChromeFromConfig`, which re-reads the config file when it
##   changes) reach every document's VM.
## - `invalidateBaselines`: HEAD may have moved (save, focus, a VCS refresh).
##
## THE UI THREAD NEVER WAITS. `syncDocument` costs one text comparison when
## the document's version moved (a prefix/suffix scan to find the changed
## lines, then O(hunks) shifting); `tick` drains finished work and dispatches
## what is due; git and the language servers run on other threads.
##
## Native (C) backend only.

when defined(js):
  {.error: "native_gutter_host.nim is native-only".}

import std/[os, tables, times]


import isonim/core/signals

import ../viewmodels/gutter_services_vm
import ../viewmodels/editor_diagnostics
import ./vcs_gutter_worker
import ./native_lsp_gutter_client

export gutter_services_vm

const
  LspQuietMs* = 5000'i64
    ## How long after the last message to a server the host keeps asking to
    ## be polled for its answers (a server publishes after a `didChange`).
  LspRestartBackoffMs = [1000'i64, 2000, 4000]
  NativeGutterPollMs* = 25
    ## The poll period a loop uses while `needsPolling`.

type
  NativeLspServerSpec* = object
    kind*: string
      ## The Desktop's LSP kind (`index/lsp_bridge`): "rust", "ruby", "nim".
    languageId*: string
    command*: string
    args*: seq[string]

  LspSpecResolver* = proc(path: string): NativeLspServerSpec {.closure.}
    ## The server for a file, or a spec with an empty `command` for none.

  NativeGutterDoc = ref object
    path: string
    uri: string
    vm: GutterServicesVM
    lastText: string
    lastVersion: int64
    lspKind: string
    languageId: string
    lspOpened: bool
    lspSentVersion: uint64
    lastSnapshotVersion: uint64

  LspSlot = ref object
    spec: NativeLspServerSpec
    client: NativeLspGutterClient
    restarts: int
    restartDueMs: int64
      ## -1: no restart pending.
    gaveUp: bool
    lastActivityMs: int64

  NativeGutterHost* = ref object
    worker: VcsGutterWorker
    docs: OrderedTable[string, NativeGutterDoc]
    lsp: Table[string, LspSlot]
    specFor: LspSpecResolver
    lspEnabled*: bool
    chrome: EditorChromeSettings
    configPath: string
    configMtime: Time
    configProblems*: seq[string]
    wakeWrite: cint
    changed: bool
    lastNowMs: int64
      ## The newest clock reading the loop gave the host.

proc lspCommandFromEnv(envName, fallback: string): string =
  let v = getEnv(envName)
  if v.len > 0: v else: fallback

proc defaultLspSpecFor*(path: string): NativeLspServerSpec =
  ## The Desktop's language servers (`index/lsp_bridge.configuredBridges`),
  ## by file extension, honouring the same command overrides. A command that
  ## is not on PATH yields no server (the gutter shows no LSP marks).
  let ext = path.splitFile.ext
  result = case ext
    of ".rs": NativeLspServerSpec(kind: "rust", languageId: "rust",
               command: lspCommandFromEnv("CODETRACER_LS_COMMAND", "rust-analyzer"))
    of ".rb": NativeLspServerSpec(kind: "ruby", languageId: "ruby",
               command: lspCommandFromEnv("CODETRACER_RUBY_LS_COMMAND", "ruby-lsp"))
    of ".nim", ".nims", ".nimble":
      NativeLspServerSpec(kind: "nim", languageId: "nim",
               command: lspCommandFromEnv("CODETRACER_NIM_LS_COMMAND", "nimlangserver"))
    else: NativeLspServerSpec()
  if result.command.len > 0 and findExe(result.command).len == 0 and
     not fileExists(result.command):
    result.command = ""

proc nativeGutterLspEnabledByDefault*(): bool =
  ## `CODETRACER_GUTTER_LSP=0` turns the gutter's language servers off (a
  ## machine where starting rust-analyzer per window is unwanted).
  getEnv("CODETRACER_GUTTER_LSP", "1") != "0"

proc newNativeGutterHost*(wakeWrite: cint = -1;
                          lspEnabled = nativeGutterLspEnabledByDefault();
                          specFor: LspSpecResolver = nil;
                          chrome = DefaultEditorChromeSettings): NativeGutterHost =
  NativeGutterHost(
    worker: startVcsGutterWorker(wakeWrite = wakeWrite),
    docs: initOrderedTable[string, NativeGutterDoc](),
    lsp: initTable[string, LspSlot](),
    specFor: (if specFor.isNil: defaultLspSpecFor else: specFor),
    lspEnabled: lspEnabled,
    chrome: chrome.normalized,
    wakeWrite: wakeWrite)

proc toFileUri(path: string): string =
  "file://" & (if path.isAbsolute: path else: absolutePath(path))

# ---------------------------------------------------------------------------
# Language servers
# ---------------------------------------------------------------------------

proc docsOfKind(h: NativeGutterHost; kind: string): seq[NativeGutterDoc] =
  for d in h.docs.values:
    if d.lspKind == kind: result.add d

proc startSlotClient(h: NativeGutterHost; slot: LspSlot; nowMs: int64) =
  try:
    slot.client = startNativeLspGutterClient(
      slot.spec.command, slot.spec.args,
      workingDir = getCurrentDir(), wakeWrite = h.wakeWrite)
    slot.lastActivityMs = nowMs
  except CatchableError, OSError:
    slot.client = nil
    slot.gaveUp = true

proc slotFor(h: NativeGutterHost; spec: NativeLspServerSpec;
             nowMs: int64): LspSlot =
  if not h.lspEnabled or spec.command.len == 0: return nil
  if h.lsp.hasKey(spec.kind):
    return h.lsp[spec.kind]
  result = LspSlot(spec: spec, restartDueMs: -1)
  h.lsp[spec.kind] = result
  h.startSlotClient(result, nowMs)

proc lspProviderFor(h: NativeGutterHost; doc: NativeGutterDoc;
                    slot: LspSlot): LspGutterProvider =
  ## The service's debounced "request diagnostics" is the document sync:
  ## `didOpen` the first time, a full-text `didChange` after; the server
  ## answers with `publishDiagnostics`, which `tick` routes back. Code
  ## actions and cancellation go through the slot's current client (it can
  ## be restarted underneath).
  let hostRef = h
  let d = doc
  let s = slot
  LspGutterProvider(
    requestDiagnostics: proc(req: LspDiagnosticsRequest;
                             onDone: LspDiagnosticsCallback) =
      # Answered by `publishDiagnostics`, not through `onDone`.
      let c = s.client
      if c.isNil or not c.running or not c.initialized:
        # Not ready: `tick` syncs the document once the server is.
        d.lspOpened = false
        return
      if not d.lspOpened:
        c.sendDidOpen(d.uri, d.languageId, req.documentVersion, req.text)
        d.lspOpened = true
      else:
        c.sendDidChange(d.uri, req.documentVersion, req.text)
      d.lspSentVersion = req.documentVersion
      s.lastActivityMs = hostRef.lastNowMs,
    requestCodeActions: proc(req: LspCodeActionRequest;
                             onDone: LspCodeActionCallback) =
      let c = s.client
      if c.isNil: return
      makeLspGutterProvider(c).requestCodeActions(req, onDone),
    cancelRequest: proc(reqId: uint64) =
      let c = s.client
      if not c.isNil: c.sendCancelRequest(reqId)
  )

proc drainLsp(h: NativeGutterHost; slot: LspSlot; nowMs: int64): bool =
  ## Route a server's events to the documents they name. Answers whether any
  ## arrived.
  let c = slot.client
  if c.isNil: return false
  let wasInitialized = c.initialized
  let docs = h.docsOfKind(slot.spec.kind)
  # Diagnostics name a document; readiness and a crash concern every
  # document this server serves.
  proc svcFor(uri: string): LspGutterService =
    for d in docs:
      if d.uri == uri: return d.vm.lsp
    nil
  proc allSvcs(): seq[LspGutterService] =
    for d in docs: result.add d.vm.lsp
  let n = c.drainRouted(svcFor, allSvcs, nowMs)
  if n > 0:
    slot.lastActivityMs = nowMs
  if not wasInitialized and c.initialized:
    # Ready now: every document of this kind syncs on its next tick (a
    # restarted server counts the restart).
    for d in docs:
      d.lspOpened = false
      if slot.restarts > 0: d.vm.lsp.onServerRestarted(nowMs)
      else: d.vm.lsp.onServerReady(nowMs)
  if not c.running and slot.restartDueMs < 0 and not slot.gaveUp:
    # Crashed (the services were told by the drain): schedule a restart.
    if slot.restarts < LspRestartBackoffMs.len:
      slot.restartDueMs = nowMs + LspRestartBackoffMs[slot.restarts]
    else:
      slot.gaveUp = true
  n > 0

proc restartDue(h: NativeGutterHost; slot: LspSlot; nowMs: int64) =
  if slot.restartDueMs < 0 or nowMs < slot.restartDueMs: return
  slot.restartDueMs = -1
  inc slot.restarts
  if not slot.client.isNil:
    slot.client.stop()
  h.startSlotClient(slot, nowMs)
  for d in h.docsOfKind(slot.spec.kind):
    d.lspOpened = false
    d.vm.lsp.serverStatus = lssRestarting

# ---------------------------------------------------------------------------
# Documents
# ---------------------------------------------------------------------------

proc newDoc(h: NativeGutterHost; path, text: string; version: int64;
            nowMs: int64): NativeGutterDoc =
  result = NativeGutterDoc(path: path, uri: toFileUri(path),
                           lastText: text, lastVersion: version)
  let spec = h.specFor(path)
  let slot = h.slotFor(spec, nowMs)
  var lspProvider = LspGutterProvider()
  if not slot.isNil:
    result.lspKind = spec.kind
    result.languageId = spec.languageId
    lspProvider = h.lspProviderFor(result, slot)
  result.vm = createGutterServicesVM(
    vcsProvider = h.worker.makeVcsGutterProvider(),
    lspProvider = lspProvider,
    initialChrome = h.chrome)
  if slot.isNil or slot.client.isNil:
    result.vm.lsp.serverStatus = lssUnavailable
  elif not slot.client.initialized:
    result.vm.lsp.serverStatus = lssStarting
  result.vm.openDocument(path, result.uri, text, nowMs)

proc syncDocument*(h: NativeGutterHost; path, text: string; version: int64;
                   nowMs: int64; visible = true;
                   firstLine1 = 0; lastLine1 = 0) =
  ## Tell the host what document `path` holds now. `version` is the editor's
  ## own document version (anything that changes when the text does): equal
  ## to the last call's, the text is not even compared. A new path opens a
  ## document; a changed version becomes ONE edit range (the lines between
  ## the common prefix and suffix) so the marks shift at once and the
  ## services re-diff after their debounce. `firstLine1..lastLine1`: the lines
  ## on screen (0: unchanged).
  if h.isNil or path.len == 0: return
  h.lastNowMs = max(h.lastNowMs, nowMs)
  var doc = h.docs.getOrDefault(path, nil)
  if doc.isNil:
    doc = h.newDoc(path, text, version, nowMs)
    h.docs[path] = doc
    h.changed = true
  elif version != doc.lastVersion:
    doc.lastVersion = version
    if text != doc.lastText:
      let r = editRangeBetween(doc.lastText, text)
      doc.lastText = text
      doc.vm.applyEdit(text, r.startLine1, r.oldEndLine1, r.newEndLine1, nowMs)
      h.changed = true
  doc.vm.vcs.visible = visible
  if firstLine1 > 0 and lastLine1 >= firstLine1:
    doc.vm.setViewport(firstLine1, lastLine1)

proc hasDocument*(h: NativeGutterHost; path: string): bool =
  not h.isNil and h.docs.hasKey(path)

proc documentPaths*(h: NativeGutterHost): seq[string] =
  if h.isNil: return
  for p in h.docs.keys: result.add p

proc vmOf*(h: NativeGutterHost; path: string): GutterServicesVM =
  ## The document's ViewModel (nil when not open) — for headless checks and
  ## for a front-end that draws more than the snapshot carries.
  if h.isNil: return nil
  let d = h.docs.getOrDefault(path, nil)
  if d.isNil: nil else: d.vm

proc closeDocument*(h: NativeGutterHost; path: string) =
  if h.isNil or not h.docs.hasKey(path): return
  let doc = h.docs[path]
  h.docs.del(path)
  if doc.lspOpened and h.lsp.hasKey(doc.lspKind):
    let c = h.lsp[doc.lspKind].client
    if not c.isNil: c.sendDidClose(doc.uri)
  h.changed = true

proc retainOnly*(h: NativeGutterHost; paths: openArray[string]) =
  ## Close every document not in `paths` (the editor closed it).
  if h.isNil: return
  var gone: seq[string] = @[]
  for p in h.docs.keys:
    if p notin paths: gone.add p
  for p in gone: h.closeDocument(p)

proc setBuildDiagnostics*(h: NativeGutterHost; path: string;
                          diags: openArray[EditorDiagnostic]) =
  ## The last build's diagnostics for `path`, merged with the live LSP ones.
  if h.isNil: return
  let d = h.docs.getOrDefault(path, nil)
  if d.isNil: return
  if d.vm.lsp.buildDiagnostics != @diags:
    d.vm.setBuildDiagnostics(diags)
    h.changed = true

proc setExecutionLine*(h: NativeGutterHost; path: string; line1: int;
                       inspectionLine1 = 0) =
  ## The replay's execution line in `path` (0: not in this file).
  if h.isNil: return
  let d = h.docs.getOrDefault(path, nil)
  if d.isNil: return
  let before = d.vm.snapshotVersion.val
  d.vm.setExecutionLine(line1, inspectionLine1)
  if d.vm.snapshotVersion.val != before: h.changed = true

proc setChrome*(h: NativeGutterHost; settings: EditorChromeSettings) =
  ## The editor chrome settings (gutter style and toggles) for every document.
  if h.isNil: return
  let norm = settings.normalized
  if norm == h.chrome: return
  h.chrome = norm
  for d in h.docs.values:
    d.vm.setChromeSettings(norm)
  h.changed = true

proc chrome*(h: NativeGutterHost): EditorChromeSettings =
  if h.isNil: DefaultEditorChromeSettings else: h.chrome

proc refreshChromeFromConfig*(h: NativeGutterHost; configPath: string): bool =
  ## Read the gutter settings from the config file when it changed since the
  ## last call (a stat per call; the file is read only when it moved), so a
  ## settings change made while the window is open reaches the gutter.
  ## Answers whether the settings changed.
  if h.isNil: return false
  if configPath.len == 0 or not fileExists(configPath):
    if h.configPath.len > 0:
      h.configPath = ""
      let before = h.chrome
      h.setChrome(DefaultEditorChromeSettings)
      return h.chrome != before
    return false
  let mtime = try: getLastModificationTime(configPath) except OSError: Time()
  if configPath == h.configPath and mtime == h.configMtime:
    return false
  h.configPath = configPath
  h.configMtime = mtime
  let text = try: readFile(configPath) except IOError, OSError: ""
  let (settings, problems) = editorChromeSettingsOfConfigText(text)
  h.configProblems = problems
  let before = h.chrome
  h.setChrome(settings)
  h.chrome != before

proc invalidateBaselines*(h: NativeGutterHost; nowMs: int64) =
  ## HEAD may have moved (save, focus regained, a VCS refresh): every
  ## document re-reads it on its next tick.
  if h.isNil: return
  for d in h.docs.values:
    d.vm.invalidateVcsBaseline(nowMs)

# ---------------------------------------------------------------------------
# The loop's side
# ---------------------------------------------------------------------------

proc tick*(h: NativeGutterHost; nowMs: int64): bool =
  ## Deliver finished git diffs and server messages, restart a crashed server
  ## when its backoff ran out, and dispatch whatever is due. Never blocks.
  ## Answers whether any document's gutter changed (draw again).
  if h.isNil: return false
  h.lastNowMs = max(h.lastNowMs, nowMs)
  result = h.changed
  h.changed = false
  discard h.worker.drain()
  for slot in h.lsp.values:
    h.restartDue(slot, nowMs)
    discard h.drainLsp(slot, nowMs)
  for d in h.docs.values:
    d.vm.tick(nowMs)
  for d in h.docs.values:
    let v = d.vm.snapshotVersion.val
    if v != d.lastSnapshotVersion:
      d.lastSnapshotVersion = v
      result = true

proc nextDeadlineMs*(h: NativeGutterHost): int64 =
  ## The earliest debounce, LSP or folding deadline across every document, or
  ## a pending server restart; -1 when nothing is scheduled.
  if h.isNil: return -1
  result = -1
  for d in h.docs.values:
    let t = d.vm.nextDeadlineMs()
    if t >= 0 and (result < 0 or t < result): result = t
  for slot in h.lsp.values:
    if slot.restartDueMs >= 0 and (result < 0 or slot.restartDueMs < result):
      result = slot.restartDueMs

proc gitBusy*(h: NativeGutterHost): bool =
  ## A git diff is running or waiting on the worker.
  not h.isNil and h.worker.busy

proc needsPolling*(h: NativeGutterHost; nowMs: int64): bool =
  ## Work is out on another thread whose answer the loop must collect: a git
  ## diff running, or a language server spoken to in the last `LspQuietMs`
  ## (or still starting).
  if h.isNil: return false
  if h.worker.busy: return true
  for slot in h.lsp.values:
    let c = slot.client
    if c.isNil or not c.running: continue
    if not c.initialized or c.queuedFrameCount > 0 or c.pendingRequestCount > 0:
      return true
    if nowMs - slot.lastActivityMs < LspQuietMs:
      return true
  false

proc nextWakeMs*(h: NativeGutterHost; nowMs: int64): int64 =
  ## When the loop should call `tick` next: the next deadline, or within
  ## `NativeGutterPollMs` while work is out; -1 for "not until an edit".
  result = h.nextDeadlineMs()
  if h.needsPolling(nowMs):
    let poll = nowMs + NativeGutterPollMs
    if result < 0 or poll < result: result = poll

proc snapshot*(h: NativeGutterHost; path: string;
               firstLine1, lastLine1: int): GutterSnapshot =
  ## The gutter of `path` for lines `firstLine1..lastLine1` (O(lines)); an
  ## empty snapshot (`lineCount == 0`) for a document the host does not hold.
  if h.isNil: return
  let d = h.docs.getOrDefault(path, nil)
  if d.isNil: return
  d.vm.viewportSnapshot(max(1, firstLine1), max(firstLine1, lastLine1))

proc close*(h: NativeGutterHost) =
  ## Stop the git worker and every language server; never waits on them.
  if h.isNil: return
  h.docs.clear()
  for slot in h.lsp.values:
    if not slot.client.isNil:
      slot.client.stop()
  h.lsp.clear()
  if not h.worker.isNil:
    h.worker.stop()
    h.worker = nil
