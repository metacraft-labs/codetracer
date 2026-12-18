## viewmodels/lsp_gutter_service.nim — Non-blocking LSP diagnostic & quick-fix
## gutter projection service (CTFEAT-M5 / GS-AREQ1, GS-AREQ2, GS-AREQ3).
##
## Design invariants:
## 1. **Never blocks the editor thread.** Pull-diagnostic and code-action
##    queries run through async callbacks with explicit generation stamps and
##    cancellation tokens (`cancelRequest`).
## 2. **Stale-version drop.** Any `publishDiagnostics` or `codeAction` reply
##    carrying a document version older than the current buffer version is
##    dropped cleanly (`staleResponsesDropped`). The version a server reports
##    is compared with the clock the server was sent: the service's own
##    `documentVersion`, or, when a front-end syncs the server itself
##    (Monaco's `model.getVersionId()`), the `externalVersion` that front-end
##    stamps on every edit. A result with NO version is held until the buffer
##    has been quiet for `debounceMs` (`deferredUnversioned`) and discarded
##    if the user types again first, so a late answer for an older buffer
##    cannot overwrite the line-shifted marks.
## 3. **Crash / slow-server resilience.** Server crashes, hangs, or restarts
##    transition `serverStatus` cleanly (`lssCrashed` -> `lssRestarting` ->
##    `lssReady`) without deadlocking or stalling keystrokes or snapshots.
## 4. **Zero-latency edit shifting.** Edits shift existing diagnostic and
##    quick-fix line anchors immediately in O(diagnostics) while debounced
##    LSP updates are in flight.
## 5. **Unified with build diagnostics.** Merges compiler/build diagnostics
##    (`EditorDiagnostic`) cleanly with live LSP diagnostics.
## 6. **Pure Nim (C and JS backends).**

import std/[sets, strutils, tables]
import ../store/types
import ./editor_chrome_settings
import ./editor_diagnostics

type
  LspDiagnosticSeverity* = enum
    ldsError = 1
    ldsWarning = 2
    ldsInformation = 3
    ldsHint = 4

  LspDiagnosticItem* = object
    line1*: int
    col1*: int
    endLine1*: int
    endCol1*: int
    severity*: LspDiagnosticSeverity
    message*: string
    source*: string
    code*: string
    hasQuickFix*: bool

  LspCodeActionItem* = object
    title*: string
    kind*: string
      ## e.g. `"quickfix"`, `"refactor.rewrite"`, `"source.organizeImports"`
    line1*: int
    isPreferred*: bool
    commandId*: string

  LspServerStatus* = enum
    lssIdle = "idle"
    lssStarting = "starting"
    lssReady = "ready"
    lssBusy = "busy"
    lssCrashed = "crashed"
    lssRestarting = "restarting"
    lssUnavailable = "unavailable"

  LspDiagnosticsRequest* = object
    requestId*: uint64
    uri*: string
    documentVersion*: uint64
    text*: string

  LspCodeActionRequest* = object
    requestId*: uint64
    uri*: string
    documentVersion*: uint64
    line1*: int
    diagnostics*: seq[LspDiagnosticItem]

  LspDiagnosticsReply* = object
    requestId*: uint64
    uri*: string
    documentVersion*: uint64
    ok*: bool
    items*: seq[LspDiagnosticItem]
    errorMessage*: string

  LspCodeActionReply* = object
    requestId*: uint64
    uri*: string
    documentVersion*: uint64
    line1*: int
    ok*: bool
    actions*: seq[LspCodeActionItem]
    errorMessage*: string

  LspDiagnosticsCallback* = proc(reply: LspDiagnosticsReply) {.closure.}
  LspCodeActionCallback* = proc(reply: LspCodeActionReply) {.closure.}

  LspGutterProvider* = object
    requestDiagnostics*: proc(req: LspDiagnosticsRequest;
                              onDone: LspDiagnosticsCallback) {.closure.}
    requestCodeActions*: proc(req: LspCodeActionRequest;
                              onDone: LspCodeActionCallback) {.closure.}
    cancelRequest*: proc(requestId: uint64) {.closure.}

  LspGutterObserver* = proc() {.closure.}

  LspGutterService* = ref object
    uri*: string
    documentVersion*: uint64
    publishedVersion*: uint64
    currentText*: string
    cursorLine1*: int
    serverStatus*: LspServerStatus
    degradedReason*: string
    restartCount*: int
    diagnostics*: seq[LspDiagnosticItem]
    buildDiagnostics*: seq[EditorDiagnostic]
    codeActionsByLine*: Table[int, seq[LspCodeActionItem]]
    lineMarks*: Table[int, GutterDiagnosticKind]
    marksVersion*: int
      ## Bumped whenever the marks are recomputed (see the VCS service's).
    quickFixLines*: HashSet[int]
    errorCount*: int
    warningCount*: int
    infoCount*: int
    hintCount*: int
    quickFixCount*: int
    # Debouncing, generation-stamped cancellation & metrics
    debounceMs*: int64
    pendingDiagDebounce*: bool
    diagDebounceDeadlineMs*: int64
    pendingActionDebounce*: bool
    actionDebounceDeadlineMs*: int64
    nextRequestId*: uint64
    activeDiagRequestId*: uint64
    activeActionRequestId*: uint64
    provider*: LspGutterProvider
    onChange*: LspGutterObserver
    useExternalVersions*: bool
      ## The server is synced by the front-end with its own version clock;
      ## `externalVersion` is that clock's value for the current buffer.
    externalVersion*: uint64
    lastEditMs*: int64
      ## When the buffer last changed (-1: never since open).
    hasDeferredUnversioned*: bool
    deferredUnversioned*: seq[LspDiagnosticItem]
    deferredUnversionedEditMs: int64
    requestsDispatched*: int
    requestsCancelled*: int
    staleResponsesDropped*: int
    completedDiagReplies*: int
    completedActionReplies*: int

const
  DefaultLspDebounceMs* = 150'i64

func severityRank(kind: GutterDiagnosticKind): int =
  ## Higher rank wins for a line's primary gutter icon.
  ## Errors and warnings outrank quick-fix lightbulb only when displaying a
  ## single diagnostic icon; if a line has info/hint or no error/warning and
  ## carries a quick-fix, `gdkQuickFix` surfaces the lightbulb cleanly.
  case kind
  of gdkError: 50
  of gdkWarning: 40
  of gdkQuickFix: 35
  of gdkInfo: 20
  of gdkHint: 10
  of gdkNone: 0

func toGutterDiagnosticKind*(sev: LspDiagnosticSeverity): GutterDiagnosticKind =
  case sev
  of ldsError: gdkError
  of ldsWarning: gdkWarning
  of ldsInformation: gdkInfo
  of ldsHint: gdkHint

func toOverviewMarkerKind*(kind: GutterDiagnosticKind): OverviewMarkerKind =
  case kind
  of gdkError: omError
  of gdkWarning: omWarning
  of gdkInfo, gdkHint, gdkQuickFix: omInfo
  of gdkNone: omCursor

func buildSeverityToGutterKind(sev: BuildLineSeverity): GutterDiagnosticKind =
  case sev
  of blsError: gdkError
  of blsWarning: gdkWarning
  of blsInfo: gdkInfo
  of blsNone: gdkNone

proc newLspGutterService*(provider = LspGutterProvider();
                          debounceMs = DefaultLspDebounceMs;
                          onChange: LspGutterObserver = nil): LspGutterService =
  LspGutterService(
    serverStatus: lssIdle,
    cursorLine1: 1,
    lastEditMs: -1,
    codeActionsByLine: initTable[int, seq[LspCodeActionItem]](),
    lineMarks: initTable[int, GutterDiagnosticKind](),
    quickFixLines: initHashSet[int](),
    debounceMs: max(0'i64, debounceMs),
    provider: provider,
    onChange: onChange
  )

proc notifyChange(svc: LspGutterService) =
  if not svc.onChange.isNil:
    svc.onChange()

proc cancelActive(svc: LspGutterService; reqId: var uint64) =
  if reqId != 0:
    if not svc.provider.cancelRequest.isNil:
      svc.provider.cancelRequest(reqId)
    inc svc.requestsCancelled
    reqId = 0

proc recomputeProjection(svc: LspGutterService) =
  inc svc.marksVersion
  svc.lineMarks.clear()
  svc.quickFixLines.clear()
  svc.errorCount = 0
  svc.warningCount = 0
  svc.infoCount = 0
  svc.hintCount = 0
  svc.quickFixCount = 0

  proc promote(line1: int; kind: GutterDiagnosticKind) =
    if line1 < 1 or kind == gdkNone: return
    let existing = svc.lineMarks.getOrDefault(line1, gdkNone)
    if severityRank(kind) > severityRank(existing):
      svc.lineMarks[line1] = kind

  for d in svc.diagnostics:
    if d.line1 < 1: continue
    case d.severity
    of ldsError: inc svc.errorCount
    of ldsWarning: inc svc.warningCount
    of ldsInformation: inc svc.infoCount
    of ldsHint: inc svc.hintCount
    promote(d.line1, d.severity.toGutterDiagnosticKind)
    if d.hasQuickFix:
      svc.quickFixLines.incl(d.line1)
      # If the diagnostic itself is info/hint (not error/warning), promote lightbulb.
      promote(d.line1, gdkQuickFix)

  for bd in svc.buildDiagnostics:
    if bd.line < 1 or bd.severity == blsNone: continue
    case bd.severity
    of blsError: inc svc.errorCount
    of blsWarning: inc svc.warningCount
    of blsInfo: inc svc.infoCount
    of blsNone: discard
    promote(bd.line, buildSeverityToGutterKind(bd.severity))

  for line1, actions in svc.codeActionsByLine:
    if line1 < 1 or actions.len == 0: continue
    svc.quickFixLines.incl(line1)
    # Surface quick-fix lightbulb on lines without a hard error/warning, or
    # when a preferred quick-fix action is directly attached to the active line
    # without an error icon.
    let existing = svc.lineMarks.getOrDefault(line1, gdkNone)
    if existing != gdkError and existing != gdkWarning:
      svc.lineMarks[line1] = gdkQuickFix

  svc.quickFixCount = svc.quickFixLines.len

proc openDocument*(svc: LspGutterService; uri, text: string; nowMs: int64) =
  if svc.isNil: return
  svc.cancelActive(svc.activeDiagRequestId)
  svc.cancelActive(svc.activeActionRequestId)
  svc.uri = uri
  inc svc.documentVersion
  svc.currentText = text
  svc.lastEditMs = -1
  svc.hasDeferredUnversioned = false
  svc.deferredUnversioned.setLen(0)
  svc.diagnostics.setLen(0)
  svc.codeActionsByLine.clear()
  svc.recomputeProjection()
  if svc.serverStatus notin {lssCrashed, lssUnavailable}:
    svc.pendingDiagDebounce = true
    svc.diagDebounceDeadlineMs = nowMs
    svc.pendingActionDebounce = true
    svc.actionDebounceDeadlineMs = nowMs
  svc.notifyChange()

proc applyLiveEditRange*(svc: LspGutterService;
                         editStartLine, oldEndLine, newEndLine: int;
                         nowMs: int64) =
  ## Non-blocking live edit handler: bumps generation, cancels superseded
  ## requests, shifts existing diagnostic/code-action line anchors immediately,
  ## and schedules debounced LSP pull/code-action refresh. The text, when a
  ## pull provider needs it, is handed over later (`currentText`).
  if svc.isNil: return
  inc svc.documentVersion
  svc.lastEditMs = nowMs
  if svc.hasDeferredUnversioned:
    # Held for a quiet buffer that did not stay quiet: describes older text.
    svc.hasDeferredUnversioned = false
    svc.deferredUnversioned.setLen(0)
    inc svc.staleResponsesDropped
  svc.cancelActive(svc.activeDiagRequestId)
  svc.cancelActive(svc.activeActionRequestId)

  let startL = max(1, editStartLine)
  let oldEnd = max(startL, oldEndLine)
  let delta = newEndLine - oldEnd

  if delta != 0 and (svc.diagnostics.len > 0 or svc.codeActionsByLine.len > 0):
    if svc.diagnostics.len > 0:
      var shiftedDiags = newSeqOfCap[LspDiagnosticItem](svc.diagnostics.len)
      for d in svc.diagnostics:
        var nd = d
        if nd.line1 > oldEnd:
          nd.line1 = max(1, nd.line1 + delta)
          if nd.endLine1 > oldEnd:
            nd.endLine1 = max(nd.line1, nd.endLine1 + delta)
          shiftedDiags.add nd
        elif nd.line1 < startL:
          shiftedDiags.add nd
        else:
          # Diagnostic inside edited span: keep anchored at startL if lines remain.
          if newEndLine >= startL:
            nd.line1 = startL
            nd.endLine1 = max(startL, nd.endLine1 + delta)
            shiftedDiags.add nd
      svc.diagnostics = shiftedDiags

    if svc.codeActionsByLine.len > 0:
      var shiftedActions = initTable[int, seq[LspCodeActionItem]](
        max(4, svc.codeActionsByLine.len * 2))
      for ln, actions in svc.codeActionsByLine:
        if ln < startL:
          shiftedActions[ln] = actions
        elif ln > oldEnd:
          let targetLn = max(1, ln + delta)
          var moved = actions
          for a in moved.mitems: a.line1 = targetLn
          shiftedActions[targetLn] = moved
      svc.codeActionsByLine = shiftedActions
    svc.recomputeProjection()

  if svc.serverStatus notin {lssCrashed, lssUnavailable}:
    svc.pendingDiagDebounce = true
    svc.diagDebounceDeadlineMs = nowMs + svc.debounceMs
    svc.pendingActionDebounce = true
    svc.actionDebounceDeadlineMs = nowMs + svc.debounceMs
  svc.notifyChange()

proc applyLiveEdit*(svc: LspGutterService; newText: string;
                    editStartLine, oldEndLine, newEndLine: int;
                    nowMs: int64) =
  ## `applyLiveEditRange` with the buffer's new text handed over at once.
  if svc.isNil: return
  svc.currentText = newText
  svc.applyLiveEditRange(editStartLine, oldEndLine, newEndLine, nowMs)

proc setCursorLine*(svc: LspGutterService; line1: int; nowMs: int64) =
  if svc.isNil: return
  let clamped = max(1, line1)
  if svc.cursorLine1 == clamped: return
  svc.cursorLine1 = clamped
  svc.cancelActive(svc.activeActionRequestId)
  if svc.serverStatus notin {lssCrashed, lssUnavailable}:
    svc.pendingActionDebounce = true
    svc.actionDebounceDeadlineMs = nowMs + min(svc.debounceMs, 80'i64)

proc currentVersionClock(svc: LspGutterService): uint64 {.inline.} =
  if svc.useExternalVersions: svc.externalVersion else: svc.documentVersion

proc acceptDiagnostics(svc: LspGutterService; version: uint64;
                       items: openArray[LspDiagnosticItem]) =
  svc.hasDeferredUnversioned = false
  svc.deferredUnversioned.setLen(0)
  svc.diagnostics = @items
  svc.publishedVersion = if version > 0: version else: svc.currentVersionClock
  if svc.serverStatus in {lssIdle, lssStarting, lssBusy, lssRestarting}:
    svc.serverStatus = lssReady
  svc.degradedReason = ""
  inc svc.completedDiagReplies
  svc.recomputeProjection()
  svc.notifyChange()

proc applyPublishedDiagnostics*(svc: LspGutterService; uri: string;
                                version: uint64;
                                items: openArray[LspDiagnosticItem];
                                nowMs: int64 = -1): bool =
  ## Accept push (`textDocument/publishDiagnostics`) or pull diagnostics.
  ##
  ## - `version > 0` older than the version clock (`documentVersion`, or
  ##   `externalVersion` when `useExternalVersions`): dropped as stale.
  ## - `version == 0` (the server did not say): applied at once only when the
  ##   buffer has been quiet for `debounceMs` at `nowMs`; otherwise held
  ##   (`deferredUnversioned`) and applied by `poll` once it is, or discarded
  ##   by the next edit. `nowMs < 0` means "no clock": applied at once.
  ## Returns whether the diagnostics were applied now.
  if svc.isNil: return false
  if uri.len > 0 and svc.uri.len > 0 and uri != svc.uri:
    inc svc.staleResponsesDropped
    return false
  if version > 0 and version < svc.currentVersionClock:
    inc svc.staleResponsesDropped
    return false
  if version == 0 and nowMs >= 0 and svc.lastEditMs >= 0 and
     nowMs - svc.lastEditMs < svc.debounceMs:
    svc.hasDeferredUnversioned = true
    svc.deferredUnversioned = @items
    svc.deferredUnversionedEditMs = svc.lastEditMs
    return false
  svc.acceptDiagnostics(version, items)
  true

proc handleDiagnosticsReply*(svc: LspGutterService; reply: LspDiagnosticsReply): bool =
  if svc.isNil: return false
  if reply.requestId == svc.activeDiagRequestId:
    svc.activeDiagRequestId = 0
  if reply.uri != svc.uri or reply.documentVersion < svc.documentVersion:
    inc svc.staleResponsesDropped
    return false
  if not reply.ok:
    svc.degradedReason = reply.errorMessage
    if svc.serverStatus == lssBusy:
      svc.serverStatus = lssReady
    svc.notifyChange()
    return false
  # A pull reply is stamped with the service's own version at request time.
  svc.acceptDiagnostics(reply.documentVersion, reply.items)
  true

proc applyCodeActions*(svc: LspGutterService; uri: string; version: uint64;
                       line1: int; actions: openArray[LspCodeActionItem]): bool =
  if svc.isNil: return false
  if uri.len > 0 and svc.uri.len > 0 and uri != svc.uri:
    inc svc.staleResponsesDropped
    return false
  if version > 0 and version < svc.documentVersion:
    inc svc.staleResponsesDropped
    return false
  if actions.len == 0:
    svc.codeActionsByLine.del(line1)
  else:
    svc.codeActionsByLine[line1] = @actions
  inc svc.completedActionReplies
  svc.recomputeProjection()
  svc.notifyChange()
  true

proc handleCodeActionReply*(svc: LspGutterService; reply: LspCodeActionReply): bool =
  if svc.isNil: return false
  if reply.requestId == svc.activeActionRequestId:
    svc.activeActionRequestId = 0
  if reply.uri != svc.uri or reply.documentVersion < svc.documentVersion:
    inc svc.staleResponsesDropped
    return false
  if not reply.ok:
    svc.degradedReason = reply.errorMessage
    return false
  svc.applyCodeActions(reply.uri, reply.documentVersion, reply.line1, reply.actions)

proc applyBuildDiagnostics*(svc: LspGutterService;
                            diags: openArray[EditorDiagnostic]) =
  ## Integrate compiler/build diagnostics alongside LSP diagnostics.
  if svc.isNil: return
  svc.buildDiagnostics = @diags
  svc.recomputeProjection()
  svc.notifyChange()

proc onServerCrashed*(svc: LspGutterService; reason: string;
                      clearStaleDiagnostics = false) =
  ## Graceful degradation when the LSP server dies or disconnects.
  ## Cancels pending request handles so the editor never hangs or waits.
  if svc.isNil: return
  svc.activeDiagRequestId = 0
  svc.activeActionRequestId = 0
  svc.pendingDiagDebounce = false
  svc.pendingActionDebounce = false
  svc.serverStatus = lssCrashed
  svc.degradedReason = if reason.len > 0: reason else: "LSP server exited unexpectedly"
  if clearStaleDiagnostics:
    svc.diagnostics.setLen(0)
    svc.codeActionsByLine.clear()
    svc.recomputeProjection()
  svc.notifyChange()

proc onServerReady*(svc: LspGutterService; nowMs: int64) =
  ## The language server answered `initialize`: sync the document now.
  if svc.isNil: return
  svc.serverStatus = lssReady
  svc.degradedReason = ""
  svc.pendingDiagDebounce = true
  svc.diagDebounceDeadlineMs = nowMs
  svc.pendingActionDebounce = true
  svc.actionDebounceDeadlineMs = nowMs
  svc.notifyChange()

proc onServerRestarted*(svc: LspGutterService; nowMs: int64) =
  ## Mark the language server restarted and schedule a non-blocking re-sync.
  if svc.isNil: return
  inc svc.restartCount
  svc.serverStatus = lssReady
  svc.degradedReason = ""
  svc.pendingDiagDebounce = true
  svc.diagDebounceDeadlineMs = nowMs
  svc.pendingActionDebounce = true
  svc.actionDebounceDeadlineMs = nowMs
  svc.notifyChange()

proc nextDeadlineMs*(svc: LspGutterService): int64 =
  ## The earliest moment `poll` has work to do, or -1 when it has none.
  if svc.isNil or svc.uri.len == 0: return -1
  result = -1
  template consider(t: int64) =
    let tt = max(0'i64, t)
    if result < 0 or tt < result: result = tt
  if svc.hasDeferredUnversioned:
    consider(svc.deferredUnversionedEditMs + svc.debounceMs)
  if svc.serverStatus in {lssCrashed, lssUnavailable}: return
  if svc.pendingDiagDebounce and not svc.provider.requestDiagnostics.isNil:
    consider(svc.diagDebounceDeadlineMs)
  if svc.pendingActionDebounce and not svc.provider.requestCodeActions.isNil:
    consider(svc.actionDebounceDeadlineMs)

proc poll*(svc: LspGutterService; nowMs: int64) =
  ## Non-blocking pump that dispatches due debounced diagnostic and code-action
  ## queries. Never blocks waiting on the server.
  if svc.isNil or svc.uri.len == 0: return
  if svc.hasDeferredUnversioned and
     svc.lastEditMs == svc.deferredUnversionedEditMs and
     nowMs - svc.lastEditMs >= svc.debounceMs:
    let held = svc.deferredUnversioned
    svc.acceptDiagnostics(0, held)
  if svc.serverStatus in {lssCrashed, lssUnavailable}: return

  if svc.pendingDiagDebounce and nowMs >= svc.diagDebounceDeadlineMs:
    svc.pendingDiagDebounce = false
    if not svc.provider.requestDiagnostics.isNil:
      svc.cancelActive(svc.activeDiagRequestId)
      inc svc.nextRequestId
      let reqId = svc.nextRequestId
      svc.activeDiagRequestId = reqId
      svc.serverStatus = lssBusy
      inc svc.requestsDispatched
      let req = LspDiagnosticsRequest(
        requestId: reqId,
        uri: svc.uri,
        documentVersion: svc.documentVersion,
        text: svc.currentText
      )
      let selfRef = svc
      svc.provider.requestDiagnostics(req, proc(reply: LspDiagnosticsReply) =
        discard selfRef.handleDiagnosticsReply(reply)
      )

  if svc.pendingActionDebounce and nowMs >= svc.actionDebounceDeadlineMs:
    svc.pendingActionDebounce = false
    if not svc.provider.requestCodeActions.isNil:
      svc.cancelActive(svc.activeActionRequestId)
      inc svc.nextRequestId
      let reqId = svc.nextRequestId
      svc.activeActionRequestId = reqId
      inc svc.requestsDispatched
      var lineDiags: seq[LspDiagnosticItem] = @[]
      for d in svc.diagnostics:
        if d.line1 == svc.cursorLine1:
          lineDiags.add d
      let req = LspCodeActionRequest(
        requestId: reqId,
        uri: svc.uri,
        documentVersion: svc.documentVersion,
        line1: svc.cursorLine1,
        diagnostics: lineDiags
      )
      let selfRef = svc
      svc.provider.requestCodeActions(req, proc(reply: LspCodeActionReply) =
        discard selfRef.handleCodeActionReply(reply)
      )

proc diagnosticKindAt*(svc: LspGutterService; line1: int): GutterDiagnosticKind =
  if svc.isNil or svc.lineMarks.len == 0: return gdkNone
  svc.lineMarks.getOrDefault(line1, gdkNone)

proc hasQuickFixAt*(svc: LspGutterService; line1: int): bool =
  not svc.isNil and svc.quickFixLines.len > 0 and line1 in svc.quickFixLines

proc codeActionsAt*(svc: LspGutterService; line1: int): seq[LspCodeActionItem] =
  if svc.isNil: return @[]
  svc.codeActionsByLine.getOrDefault(line1, @[])

proc tooltipAt*(svc: LspGutterService; line1: int): string =
  ## Human-readable tooltip combining LSP diagnostics, build diagnostics, and
  ## available quick-fix titles on `line1`.
  if svc.isNil: return ""
  var parts: seq[string] = @[]
  for d in svc.diagnostics:
    if d.line1 == line1 and d.message.len > 0:
      let prefix = if d.source.len > 0: "[" & d.source & "] " else: ""
      parts.add prefix & d.message
  let buildHover = hoverText(svc.buildDiagnostics, line1)
  if buildHover.len > 0:
    parts.add buildHover
  for act in svc.codeActionsByLine.getOrDefault(line1, @[]):
    if act.title.len > 0:
      parts.add "Quick Fix: " & act.title
  parts.join("\n")

proc lineMarksInRange*(svc: LspGutterService; firstLine1, lastLine1: int): Table[int, GutterDiagnosticKind] =
  result = initTable[int, GutterDiagnosticKind]()
  if svc.isNil or lastLine1 < firstLine1: return
  for ln, k in svc.lineMarks:
    if ln >= firstLine1 and ln <= lastLine1:
      result[ln] = k
