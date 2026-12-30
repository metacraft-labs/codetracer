## viewmodels/ci_panel_vm.nim
##
## CiPanelVM — Front-end-agnostic headless ViewModel for the CodeTracer CI
## sidebar panel (`CIP-AREQ2`, `CIP-AREQ3`, `CIP-AREQ4`).
##
## Compiles cleanly on Native C, JS, and WASM with zero DOM/OS dependencies.
## Shared by Desktop/Web, GPUI, and TUI so every front-end displays the same
## narrow-column hierarchy (Files / VCS / Tests / CI, 220–320 px), the same
## `mcl login` auth state, and opens CI logs as read-only virtual files in
## `EditorVM` (`ct-ci://run/<id>/log`, `ct-ci://run/<id>/process/<pid>/log`).

import std/[json, options, strutils, tables]

import isonim/core/[signals, computation, owner]
import isonim/viewmodel

import ./virtual_file_model
import ./editor_vm

const
  DefaultSidebarWidthPx* = 260
  MinSidebarWidthPx* = 200
  MclLoginHintText* = "Run `mcl auth login` in your terminal to sign in to CodeTracer CI."

type
  CiAuthState* = enum
    casUnknown = "unknown"
    casUnauthenticated = "unauthenticated"
    casAuthenticated = "authenticated"
    casError = "error"

  CiRunStatusKind* = enum
    crsQueued = "Queued"
    crsRunning = "Running"
    crsSucceeded = "Succeeded"
    crsFailed = "Failed"
    crsCanceling = "Canceling"
    crsCanceled = "Canceled"
    crsUnknown = "Unknown"

  CiTenantItem* = object
    tenantId*: string
    slug*: string
    displayName*: string
    role*: string

  CiProjectItem* = object
    id*: string
    slug*: string
    displayName*: string
    repositoryUrl*: string
    defaultBranch*: string
    isRegistered*: bool
    runCount*: int

  CiRunItem* = object
    runId*: string
    tenantId*: string
    projectId*: string
    projectSlug*: string
    sequenceNumber*: int
    status*: CiRunStatusKind
    repositoryUrl*: string
    repoShortName*: string
    branchName*: string
    headCommitSha*: string
    label*: string
    processMonitoring*: bool
    queuedAt*: string
    startedAt*: string
    finishedAt*: string
    durationSeconds*: Option[int]
    exitCode*: Option[int]
    traceCount*: int

  CiProcessItem* = object
    runId*: string
    pid*: int
    parentPid*: int
    depth*: int
    binaryPath*: string
    binaryName*: string
    commandLine*: string
    exitCode*: Option[int]
    running*: bool
    traceId*: Option[string]
    hasChildren*: bool

  CiTraceItem* = object
    id*: string
    runId*: string
    pid*: Option[int]
    fileName*: string
    sizeBytes*: int64
    contentHash*: string
    uploadedAt*: string

  CiNarrowBudget* = object
    ## Computed character and pixel budgets for narrow-column rendering.
    widthPx*: int
    innerWidthPx*: int
    maxPrimaryChars*: int
    maxBranchChars*: int
    maxProcessChars*: int
    maxTraceChars*: int
    showCommitSha*: bool
    compactActions*: bool

  CiSidebarRowKind* = enum
    csrkRun = "run"
    csrkOpenLogAction = "open-log"
    csrkProcess = "process"
    csrkTrace = "trace"

  CiSidebarRow* = object
    ## Flattened, narrow-budgeted display row projected for Desktop/Web, GPUI,
    ## and TUI. Every string fits strictly inside `panelWidthPx` with zero
    ## horizontal clipping or overflow.
    kind*: CiSidebarRowKind
    key*: string
    runId*: string
    pid*: Option[int]
    traceId*: Option[string]
    indentLevel*: int
    expanded*: bool
    selected*: bool
    statusKind*: CiRunStatusKind
    statusGlyph*: string
    statusRole*: string   ## "running" | "passed" | "failed" | "canceled" | "queued" | "muted"
    primaryLabel*: string
    secondaryMeta*: string
    durationText*: string
    badgeText*: string
    fullTooltip*: string
    canCancel*: bool
    canRetry*: bool
    hasTrace*: bool
    estimatedWidthPx*: int

  # Host-injected effect callbacks (safe when nil in headless tests/storybook)
  CiVoidProc* = proc()
  CiRunIdProc* = proc(runId: string)
  CiProcessLogProc* = proc(runId: string; pid: int)
  CiTraceActionProc* = proc(runId, traceId: string)

  CiPanelVM* = ref object of ViewModel
    editorVM*: EditorVM

    # -- Auth state (strictly via `mcl login`) --
    authState*: Signal[CiAuthState]
    authUser*: Signal[string]
    authProfile*: Signal[string]
    authError*: Signal[string]
    authRemedy*: Signal[string]

    # -- Organization & project selection --
    tenants*: Signal[seq[CiTenantItem]]
    selectedTenantId*: Signal[string]
    projects*: Signal[seq[CiProjectItem]]
    selectedProjectSlug*: Signal[string]

    # -- Filters --
    branchFilter*: Signal[string]
    statusFilter*: Signal[string]
    searchQuery*: Signal[string]

    # -- Runs & detail data --
    runs*: Signal[seq[CiRunItem]]
    selectedRunId*: Signal[string]
    expandedRunIds*: Signal[seq[string]]
    runProcesses*: Signal[Table[string, seq[CiProcessItem]]]
    runTraces*: Signal[Table[string, seq[CiTraceItem]]]
    runLogs*: Signal[Table[string, seq[VirtualLogLine]]]
    runLogSequences*: Signal[Table[string, int]]
    runLogFinal*: Signal[Table[string, bool]]

    # -- Operational & layout state --
    isLoading*: Signal[bool]
    isStreaming*: Signal[bool]
    errorMessage*: Signal[string]
    panelWidthPx*: Signal[int]

    # -- Derived memos --
    availableBranches*: Memo[seq[string]]
    filteredRuns*: Memo[seq[CiRunItem]]
    narrowBudget*: Memo[CiNarrowBudget]
    displayRows*: Memo[seq[CiSidebarRow]]
    headline*: Memo[string]
    isEmpty*: Memo[bool]

    # -- Host callbacks --
    onRefresh*: Signal[CiVoidProc]
    onCheckAuth*: Signal[CiVoidProc]
    onLoadRunDetails*: Signal[CiRunIdProc]
    onOpenLog*: Signal[CiRunIdProc]
    onOpenProcessLog*: Signal[CiProcessLogProc]
    onOpenTrace*: Signal[CiTraceActionProc]
    onDownloadTrace*: Signal[CiTraceActionProc]
    onCancelRun*: Signal[CiRunIdProc]
    onRetryRun*: Signal[CiRunIdProc]

# ---------------------------------------------------------------------------
# Pure formatting & narrow-column budget helpers
# ---------------------------------------------------------------------------

proc parseRunStatus*(raw: string): CiRunStatusKind =
  case raw.strip().toLowerAscii()
  of "queued": crsQueued
  of "running", "in_progress": crsRunning
  of "succeeded", "passed", "success": crsSucceeded
  of "failed", "failure", "error": crsFailed
  of "canceling", "cancelling": crsCanceling
  of "canceled", "cancelled": crsCanceled
  else: crsUnknown

proc statusGlyph*(s: CiRunStatusKind): string =
  case s
  of crsRunning: "●"
  of crsSucceeded: "✓"
  of crsFailed: "✗"
  of crsCanceled, crsCanceling: "⊘"
  of crsQueued, crsUnknown: "○"

proc statusRole*(s: CiRunStatusKind): string =
  case s
  of crsRunning: "running"
  of crsSucceeded: "passed"
  of crsFailed: "failed"
  of crsCanceled, crsCanceling: "canceled"
  of crsQueued, crsUnknown: "queued"

proc shortRepoName*(repoUrl: string): string =
  var s = repoUrl.strip().strip(leading = false, chars = {'/'})
  if s.endsWith(".git"):
    s = s[0 ..< s.len - 4]
  let parts = s.split('/')
  if parts.len >= 2:
    return parts[^2] & "/" & parts[^1]
  s

proc shortBinaryName*(binaryPath: string): string =
  let parts = binaryPath.replace('\\', '/').split('/')
  if parts.len > 0 and parts[^1].len > 0: parts[^1]
  else: binaryPath

proc shortSha*(sha: string): string =
  if sha.len > 7: sha[0..6] else: sha

proc formatDurationCompact*(secs: Option[int]; status: CiRunStatusKind): string =
  if secs.isNone:
    return if status == crsRunning: "live" else: "—"
  let s = max(0, secs.get())
  if s < 60:
    return $s & "s"
  let m = s div 60
  let r = s mod 60
  if m < 60:
    return $m & "m" & $r & "s"
  let h = m div 60
  let rm = m mod 60
  return $h & "h" & $rm & "m"

proc formatBytesCompact*(b: int64): string =
  if b < 1024: return $b & " B"
  if b < 1024 * 1024:
    let kb10 = (b * 10) div 1024
    return $(kb10 div 10) & "." & $(kb10 mod 10) & " KB"
  let mb10 = (b * 10) div (1024 * 1024)
  return $(mb10 div 10) & "." & $(mb10 mod 10) & " MB"

proc truncateEllipsis*(s: string; maxChars: int): string =
  if maxChars <= 0:
    return ""
  if s.len <= maxChars:
    return s
  if maxChars <= 1:
    return "…"
  s[0 ..< maxChars - 1] & "…"

proc computeNarrowBudget*(widthPx: int): CiNarrowBudget =
  ## Computes strict narrow-column character and pixel budgets for 200–360+ px
  ## sidebars (calibrated so 240 px and 300 px widths never clip or overflow).
  let clamped = max(MinSidebarWidthPx, widthPx)
  let inner = max(160, clamped - 16) # 8px inset on both sides (D-11)
  # Monospace/UI average glyph width at 11-12px is ~6.8px; reserve 76px for
  # chevron + status dot + #seq + compact duration pill.
  let primaryAvailPx = max(64, inner - 84)
  let maxPrimary = max(8, primaryAvailPx div 7)
  let maxBranch = if clamped < 260: 12 else: max(14, (inner - 104) div 7)
  let maxProc = max(10, (inner - 96) div 7)
  let maxTrace = max(10, (inner - 102) div 7)
  CiNarrowBudget(
    widthPx: clamped,
    innerWidthPx: inner,
    maxPrimaryChars: maxPrimary,
    maxBranchChars: maxBranch,
    maxProcessChars: maxProc,
    maxTraceChars: maxTrace,
    showCommitSha: clamped >= 230,
    compactActions: clamped < 280,
  )

# ---------------------------------------------------------------------------
# JSON parsers (matching codetracer-ci /api/v1 payloads)
# ---------------------------------------------------------------------------

proc jsonStr(j: JsonNode; keys: openArray[string]; default = ""): string =
  if j.isNil or j.kind != JObject:
    return default
  for k in keys:
    if j.hasKey(k) and j[k].kind == JString:
      return j[k].getStr()
  default

proc jsonOptInt(j: JsonNode; key: string): Option[int] =
  if not j.isNil and j.kind == JObject and j.hasKey(key) and j[key].kind == JInt:
    return some(j[key].getInt())
  none(int)

proc parseProjectsJson*(j: JsonNode): seq[CiProjectItem] =
  result = @[]
  let arr =
    if j.kind == JArray: j
    elif j.kind == JObject and j.hasKey("items") and j["items"].kind == JArray: j["items"]
    else: newJArray()
  for it in arr:
    let repo = jsonStr(it, ["repositoryUrl"])
    result.add(CiProjectItem(
      id: jsonStr(it, ["id", "projectId"]),
      slug: jsonStr(it, ["slug"]),
      displayName: jsonStr(it, ["displayName"], shortRepoName(repo)),
      repositoryUrl: repo,
      defaultBranch: jsonStr(it, ["defaultBranch"]),
      isRegistered: it{"isRegistered"}.getBool(false),
      runCount: it{"runCount"}.getInt(0),
    ))

proc parseRunsJson*(j: JsonNode): seq[CiRunItem] =
  result = @[]
  let arr =
    if j.kind == JArray: j
    elif j.kind == JObject and j.hasKey("items") and j["items"].kind == JArray: j["items"]
    else: newJArray()
  for it in arr:
    let repo = jsonStr(it, ["repositoryUrl"])
    result.add(CiRunItem(
      runId: jsonStr(it, ["runId", "id"]),
      tenantId: jsonStr(it, ["tenantId"]),
      projectId: jsonStr(it, ["projectId"]),
      projectSlug: jsonStr(it, ["projectSlug"]),
      sequenceNumber: it{"sequenceNumber"}.getInt(0),
      status: parseRunStatus(jsonStr(it, ["status"])),
      repositoryUrl: repo,
      repoShortName: shortRepoName(repo),
      branchName: jsonStr(it, ["branchName"]),
      headCommitSha: jsonStr(it, ["headCommitSha", "commitSha"]),
      label: jsonStr(it, ["label"]),
      processMonitoring: it{"processMonitoring"}.getBool(false),
      queuedAt: jsonStr(it, ["queuedAt", "createdAt"]),
      startedAt: jsonStr(it, ["startedAt"]),
      finishedAt: jsonStr(it, ["finishedAt"]),
      durationSeconds: jsonOptInt(it, "durationSeconds"),
      exitCode: jsonOptInt(it, "exitCode"),
      traceCount: it{"traceCount"}.getInt(0),
    ))

proc parseProcessTreeJson*(runId: string; j: JsonNode): seq[CiProcessItem] =
  ## Flattens `GET /api/v1/ci/runs/{runId}/processes` (`CIProcessTree`) into
  ## depth-annotated rows ready for narrow collapsible rendering.
  result = @[]
  if j.isNil or j.kind != JObject or not j.hasKey("roots") or j["roots"].kind != JArray:
    return

  proc walk(nodes: JsonNode; depth: int; acc: var seq[CiProcessItem]) =
    if nodes.isNil or nodes.kind != JArray:
      return
    for node in nodes:
      let p = node{"process"}
      if p.isNil or p.kind != JObject:
        continue
      let binPath = jsonStr(p, ["binaryPath"])
      let exitOpt = jsonOptInt(p, "exitCode")
      let traceStr = jsonStr(p, ["traceId"])
      let kids = node{"children"}
      let hasKids = not kids.isNil and kids.kind == JArray and kids.len > 0
      acc.add(CiProcessItem(
        runId: runId,
        pid: p{"pid"}.getInt(0),
        parentPid: p{"parentPid"}.getInt(0),
        depth: depth,
        binaryPath: binPath,
        binaryName: shortBinaryName(binPath),
        commandLine: jsonStr(p, ["commandLine"]),
        exitCode: exitOpt,
        running: exitOpt.isNone,
        traceId: if traceStr.len > 0: some(traceStr) else: none(string),
        hasChildren: hasKids,
      ))
      if hasKids:
        walk(kids, depth + 1, acc)

  walk(j["roots"], 0, result)

proc parseTracesJson*(runId: string; j: JsonNode): seq[CiTraceItem] =
  result = @[]
  let arr =
    if j.kind == JArray: j
    elif j.kind == JObject and j.hasKey("traces") and j["traces"].kind == JArray: j["traces"]
    else: newJArray()
  for it in arr:
    result.add(CiTraceItem(
      id: jsonStr(it, ["id", "traceId"]),
      runId: jsonStr(it, ["runId"], runId),
      pid: jsonOptInt(it, "pid"),
      fileName: jsonStr(it, ["fileName"]),
      sizeBytes: it{"sizeBytes"}.getBiggestInt(0).int64,
      contentHash: jsonStr(it, ["contentHash"]),
      uploadedAt: jsonStr(it, ["uploadedAt"]),
    ))

proc parseLogChunksJson*(j: JsonNode; startLineNumber = 1): tuple[
    lines: seq[VirtualLogLine], nextSequence: int, isFinal: bool] =
  result.lines = @[]
  result.nextSequence = 0
  result.isFinal = false
  if j.isNil or j.kind != JObject:
    return
  result.nextSequence = j{"nextSequence"}.getInt(0)
  result.isFinal = j{"isFinal"}.getBool(false)
  var lineNo = startLineNumber
  if j.hasKey("chunks") and j["chunks"].kind == JArray:
    for ch in j["chunks"]:
      if ch.hasKey("lines") and ch["lines"].kind == JArray:
        for ln in ch["lines"]:
          result.lines.add(parseAnsiLogLine(
            lineNumber = lineNo,
            rawText = jsonStr(ln, ["text"]),
            timestamp = jsonStr(ln, ["ts", "timestamp"]),
            stream = jsonStr(ln, ["stream"], "stdout"),
            pid = jsonOptInt(ln, "pid"),
          ))
          inc lineNo

# ---------------------------------------------------------------------------
# Actions & state mutations
# ---------------------------------------------------------------------------

proc attachEditorVM*(vm: CiPanelVM; editor: EditorVM) =
  vm.editorVM = editor

proc setPanelWidth*(vm: CiPanelVM; widthPx: int) =
  vm.panelWidthPx.val = max(MinSidebarWidthPx, widthPx)

proc setUnauthenticated*(vm: CiPanelVM;
                         message = "Sign in with mcl auth login to view CodeTracer CI runs.",
                         remedy = MclLoginHintText) =
  vm.authState.val = casUnauthenticated
  vm.authUser.val = ""
  vm.authError.val = message
  vm.authRemedy.val = remedy
  vm.isLoading.val = false
  vm.isStreaming.val = false
  vm.runs.val = @[]
  vm.projects.val = @[]

proc setAuthError*(vm: CiPanelVM; message: string) =
  vm.authState.val = casError
  vm.authError.val = message
  vm.isLoading.val = false

proc setAuthenticated*(vm: CiPanelVM; user, profile: string;
                       tenants: seq[CiTenantItem]) =
  vm.authState.val = casAuthenticated
  vm.authUser.val = user
  vm.authProfile.val = profile
  vm.authError.val = ""
  vm.tenants.val = tenants
  if vm.selectedTenantId.val.len == 0 and tenants.len > 0:
    vm.selectedTenantId.val = tenants[0].tenantId

proc selectTenant*(vm: CiPanelVM; tenantId: string) =
  vm.selectedTenantId.val = tenantId
  vm.selectedProjectSlug.val = ""
  let hook = vm.onRefresh.val
  if hook != nil:
    hook()

proc setProjects*(vm: CiPanelVM; projects: seq[CiProjectItem]) =
  vm.projects.val = projects

proc setProjectFilter*(vm: CiPanelVM; projectSlug: string) =
  vm.selectedProjectSlug.val = projectSlug

proc setBranchFilter*(vm: CiPanelVM; branch: string) =
  vm.branchFilter.val = branch

proc setStatusFilter*(vm: CiPanelVM; status: string) =
  vm.statusFilter.val = status

proc setSearchQuery*(vm: CiPanelVM; query: string) =
  vm.searchQuery.val = query

proc clearFilters*(vm: CiPanelVM) =
  vm.selectedProjectSlug.val = ""
  vm.branchFilter.val = ""
  vm.statusFilter.val = ""
  vm.searchQuery.val = ""

proc setRuns*(vm: CiPanelVM; runs: seq[CiRunItem]) =
  vm.runs.val = runs
  vm.isLoading.val = false
  vm.errorMessage.val = ""
  var anyRunning = false
  for r in runs:
    if r.status == crsRunning:
      anyRunning = true
      break
  vm.isStreaming.val = anyRunning

proc setRunProcesses*(vm: CiPanelVM; runId: string; processes: seq[CiProcessItem]) =
  var tbl = vm.runProcesses.val
  tbl[runId] = processes
  vm.runProcesses.val = tbl

proc setRunTraces*(vm: CiPanelVM; runId: string; traces: seq[CiTraceItem]) =
  var tbl = vm.runTraces.val
  tbl[runId] = traces
  vm.runTraces.val = tbl
  # Keep run's traceCount synchronized with loaded traces.
  var runs = vm.runs.val
  var changed = false
  for i in 0 ..< runs.len:
    if runs[i].runId == runId and runs[i].traceCount != traces.len:
      runs[i].traceCount = traces.len
      changed = true
  if changed:
    vm.runs.val = runs

proc setRunLogs*(vm: CiPanelVM; runId: string; lines: seq[VirtualLogLine];
                 lastSequence = 0; isFinal = true) =
  var logsTbl = vm.runLogs.val
  logsTbl[runId] = lines
  vm.runLogs.val = logsTbl

  var seqTbl = vm.runLogSequences.val
  seqTbl[runId] = lastSequence
  vm.runLogSequences.val = seqTbl

  var finTbl = vm.runLogFinal.val
  finTbl[runId] = isFinal
  vm.runLogFinal.val = finTbl

proc findRun*(vm: CiPanelVM; runId: string): Option[CiRunItem] =
  for r in vm.runs.val:
    if r.runId == runId:
      return some(r)
  none(CiRunItem)

proc toggleRunExpanded*(vm: CiPanelVM; runId: string) =
  vm.selectedRunId.val = runId
  var expanded = vm.expandedRunIds.val
  let idx = expanded.find(runId)
  if idx >= 0:
    expanded.delete(idx)
    vm.expandedRunIds.val = expanded
  else:
    expanded.add(runId)
    vm.expandedRunIds.val = expanded
    let hook = vm.onLoadRunDetails.val
    if hook != nil:
      hook(runId)

proc expandRun*(vm: CiPanelVM; runId: string) =
  vm.selectedRunId.val = runId
  var expanded = vm.expandedRunIds.val
  if expanded.find(runId) < 0:
    expanded.add(runId)
    vm.expandedRunIds.val = expanded
  let hook = vm.onLoadRunDetails.val
  if hook != nil:
    hook(runId)

proc selectRun*(vm: CiPanelVM; runId: string) =
  vm.selectedRunId.val = runId

proc firstTraceForRun(vm: CiPanelVM; runId: string;
                      pid = none(int)): Option[CiTraceItem] =
  let tracesTbl = vm.runTraces.val
  if not tracesTbl.hasKey(runId):
    return none(CiTraceItem)
  let traces = tracesTbl[runId]
  if pid.isSome:
    for t in traces:
      if t.pid == pid:
        return some(t)
  if traces.len > 0:
    return some(traces[0])
  none(CiTraceItem)

proc openRunLog*(vm: CiPanelVM; runId: string): VirtualFileTab =
  ## Opens the CI run log as a read-only virtual file (`ct-ci://run/<id>/log`)
  ## in `EditorVM` (main editor area) by default (`CIP-AREQ4`).
  vm.selectedRunId.val = runId
  let runOpt = vm.findRun(runId)
  let title =
    if runOpt.isSome:
      let r = runOpt.get()
      let lbl = if r.label.len > 0: r.label else: r.repoShortName
      "CI #" & $r.sequenceNumber & " · " & lbl
    else:
      "CI Log · " & runId
  let subtitle =
    if runOpt.isSome:
      let r = runOpt.get()
      r.branchName & " @ " & shortSha(r.headCommitSha) & " · " & $r.status
    else:
      ""
  let lines = vm.runLogs.val.getOrDefault(runId, @[])
  let isFinal = vm.runLogFinal.val.getOrDefault(runId,
    if runOpt.isSome: runOpt.get().status notin {crsQueued, crsRunning} else: true)
  let lastSeq = vm.runLogSequences.val.getOrDefault(runId, 0)
  let linkedTrace = vm.firstTraceForRun(runId)

  result = initCiVirtualLogTab(
    runId = runId,
    title = title,
    subtitle = subtitle,
    lines = lines,
    pid = none(int),
    traceId = if linkedTrace.isSome: some(linkedTrace.get().id) else: none(string),
    traceFileName = if linkedTrace.isSome: linkedTrace.get().fileName else: "",
    isLiveStreaming = not isFinal,
    autoTail = not isFinal,
    lastSequence = lastSeq,
  )
  if vm.editorVM != nil:
    vm.editorVM.openVirtualFile(result)
  let hook = vm.onOpenLog.val
  if hook != nil:
    hook(runId)

proc openProcessLog*(vm: CiPanelVM; runId: string; pid: int): VirtualFileTab =
  ## Opens a single process's filtered log as a read-only virtual file
  ## (`ct-ci://run/<id>/process/<pid>/log`) in `EditorVM` (`CIP-AREQ4`).
  vm.selectedRunId.val = runId
  let runOpt = vm.findRun(runId)
  var procName = "pid " & $pid
  var procTraceId = none(string)
  if vm.runProcesses.val.hasKey(runId):
    for p in vm.runProcesses.val[runId]:
      if p.pid == pid:
        procName = p.binaryName & " [" & $pid & "]"
        procTraceId = p.traceId
        break
  let title =
    if runOpt.isSome:
      "CI #" & $runOpt.get().sequenceNumber & " · " & procName
    else:
      "CI Log · " & procName
  let subtitle =
    if runOpt.isSome:
      let r = runOpt.get()
      r.branchName & " @ " & shortSha(r.headCommitSha) & " · PID " & $pid
    else:
      "PID " & $pid

  var filteredLines: seq[VirtualLogLine] = @[]
  var lineNo = 1
  for ln in vm.runLogs.val.getOrDefault(runId, @[]):
    if ln.pid == some(pid):
      var copyLn = ln
      copyLn.lineNumber = lineNo
      inc lineNo
      filteredLines.add(copyLn)

  let isFinal = vm.runLogFinal.val.getOrDefault(runId,
    if runOpt.isSome: runOpt.get().status notin {crsQueued, crsRunning} else: true)
  let lastSeq = vm.runLogSequences.val.getOrDefault(runId, 0)
  let linkedTrace = vm.firstTraceForRun(runId, some(pid))
  let effectiveTraceId =
    if procTraceId.isSome: procTraceId
    elif linkedTrace.isSome: some(linkedTrace.get().id)
    else: none(string)

  result = initCiVirtualLogTab(
    runId = runId,
    title = title,
    subtitle = subtitle,
    lines = filteredLines,
    pid = some(pid),
    traceId = effectiveTraceId,
    traceFileName = if linkedTrace.isSome: linkedTrace.get().fileName else: "",
    isLiveStreaming = not isFinal,
    autoTail = not isFinal,
    lastSequence = lastSeq,
  )
  if vm.editorVM != nil:
    vm.editorVM.openVirtualFile(result)
  let hook = vm.onOpenProcessLog.val
  if hook != nil:
    hook(runId, pid)

proc applyLiveLogChunk*(vm: CiPanelVM; runId: string;
                        newLines: seq[VirtualLogLine];
                        sequence: int; isFinal: bool) =
  ## Applies a live SSE log chunk to `CiPanelVM` AND streams it directly into
  ## any open virtual file tabs in `EditorVM` (both full run log and matching
  ## per-PID process logs!).
  var logsTbl = vm.runLogs.val
  var existing = logsTbl.getOrDefault(runId, @[])
  var numbered: seq[VirtualLogLine] = @[]
  var nextNo = existing.len + 1
  for ln in newLines:
    var item = ln
    item.lineNumber = nextNo
    inc nextNo
    existing.add(item)
    numbered.add(item)
  logsTbl[runId] = existing
  vm.runLogs.val = logsTbl

  var seqTbl = vm.runLogSequences.val
  seqTbl[runId] = max(seqTbl.getOrDefault(runId, 0), sequence)
  vm.runLogSequences.val = seqTbl

  var finTbl = vm.runLogFinal.val
  finTbl[runId] = isFinal
  vm.runLogFinal.val = finTbl

  if vm.editorVM != nil:
    let fullUri = ciRunLogUri(runId)
    vm.editorVM.appendVirtualLogLines(fullUri, numbered, sequence, isFinal)
    # Also stream matching lines into any open per-process virtual log tabs.
    var pidBuckets = initTable[int, seq[VirtualLogLine]]()
    for ln in numbered:
      if ln.pid.isSome:
        pidBuckets.mgetOrPut(ln.pid.get(), @[]).add(ln)
    for pid, pLines in pidBuckets.pairs:
      vm.editorVM.appendVirtualLogLines(ciProcessLogUri(runId, pid), pLines, sequence, isFinal)
    if isFinal:
      # Mark all open process tabs for this run as no longer streaming.
      for tab in vm.editorVM.virtualFiles.val:
        if tab.runId == runId and tab.pid.isSome:
          vm.editorVM.appendVirtualLogLines(tab.uri, @[], sequence, isFinal = true)

proc applyLiveRunStatus*(vm: CiPanelVM; runId: string; status: CiRunStatusKind;
                         durationSeconds = none(int); exitCode = none(int)) =
  var runs = vm.runs.val
  var anyRunning = false
  for i in 0 ..< runs.len:
    if runs[i].runId == runId:
      runs[i].status = status
      if durationSeconds.isSome:
        runs[i].durationSeconds = durationSeconds
      if exitCode.isSome:
        runs[i].exitCode = exitCode
    if runs[i].status == crsRunning:
      anyRunning = true
  vm.runs.val = runs
  vm.isStreaming.val = anyRunning

proc refreshOpenLogTabs*(vm: CiPanelVM; runId: string) =
  ## Re-fills every open virtual log tab of `runId` (the full run log and each
  ## per-process log) from the logs, processes and traces now held for that
  ## run, without focusing any of them or opening new ones. Used by a host
  ## bridge when `ct ci logs` / `ct ci traces` answer after the user already
  ## opened the tab, so the tab gains its lines and its "Open Trace" link.
  if vm.editorVM.isNil:
    return
  let runOpt = vm.findRun(runId)
  let allLines = vm.runLogs.val.getOrDefault(runId, @[])
  let isFinal = vm.runLogFinal.val.getOrDefault(runId,
    if runOpt.isSome: runOpt.get().status notin {crsQueued, crsRunning} else: true)
  let lastSeq = vm.runLogSequences.val.getOrDefault(runId, 0)
  for tab in vm.editorVM.virtualFiles.val:
    if tab.runId != runId:
      continue
    if tab.pid.isNone:
      let linked = vm.firstTraceForRun(runId)
      discard vm.editorVM.replaceVirtualLogContent(tab.uri, allLines,
        if linked.isSome: some(linked.get().id) else: none(string),
        if linked.isSome: linked.get().fileName else: "",
        lastSeq, isFinal)
    else:
      let pid = tab.pid.get()
      var filtered: seq[VirtualLogLine] = @[]
      var lineNo = 1
      for ln in allLines:
        if ln.pid == some(pid):
          var copyLn = ln
          copyLn.lineNumber = lineNo
          inc lineNo
          filtered.add(copyLn)
      var traceId = none(string)
      if vm.runProcesses.val.hasKey(runId):
        for p in vm.runProcesses.val[runId]:
          if p.pid == pid:
            traceId = p.traceId
            break
      let linked = vm.firstTraceForRun(runId, some(pid))
      if traceId.isNone and linked.isSome:
        traceId = some(linked.get().id)
      discard vm.editorVM.replaceVirtualLogContent(tab.uri, filtered, traceId,
        if linked.isSome: linked.get().fileName else: "",
        lastSeq, isFinal)

proc triggerRefresh*(vm: CiPanelVM) =
  vm.isLoading.val = true
  let hook = vm.onRefresh.val
  if hook != nil:
    hook()

proc triggerOpenTrace*(vm: CiPanelVM; runId, traceId: string) =
  let hook = vm.onOpenTrace.val
  if hook != nil:
    hook(runId, traceId)

proc triggerDownloadTrace*(vm: CiPanelVM; runId, traceId: string) =
  let hook = vm.onDownloadTrace.val
  if hook != nil:
    hook(runId, traceId)

proc triggerCancelRun*(vm: CiPanelVM; runId: string) =
  let hook = vm.onCancelRun.val
  if hook != nil:
    hook(runId)

proc triggerRetryRun*(vm: CiPanelVM; runId: string) =
  let hook = vm.onRetryRun.val
  if hook != nil:
    hook(runId)

# ---------------------------------------------------------------------------
# Factory
# ---------------------------------------------------------------------------

proc createCiPanelVM*(editorVM: EditorVM = nil;
                      initialWidthPx = DefaultSidebarWidthPx): CiPanelVM =
  withViewModel proc(dispose: proc()): CiPanelVM =
    let authState = createSignal(casUnknown)
    let authUser = createSignal("")
    let authProfile = createSignal("default")
    let authError = createSignal("")
    let authRemedy = createSignal(MclLoginHintText)

    let tenants = createSignal(newSeq[CiTenantItem]())
    let selectedTenantId = createSignal("")
    let projects = createSignal(newSeq[CiProjectItem]())
    let selectedProjectSlug = createSignal("")

    let branchFilter = createSignal("")
    let statusFilter = createSignal("")
    let searchQuery = createSignal("")

    let runs = createSignal(newSeq[CiRunItem]())
    let selectedRunId = createSignal("")
    let expandedRunIds = createSignal(newSeq[string]())
    let runProcesses = createSignal(initTable[string, seq[CiProcessItem]]())
    let runTraces = createSignal(initTable[string, seq[CiTraceItem]]())
    let runLogs = createSignal(initTable[string, seq[VirtualLogLine]]())
    let runLogSequences = createSignal(initTable[string, int]())
    let runLogFinal = createSignal(initTable[string, bool]())

    let isLoading = createSignal(false)
    let isStreaming = createSignal(false)
    let errorMessage = createSignal("")
    let panelWidthPx = createSignal(max(MinSidebarWidthPx, initialWidthPx))

    # TYPED VARS, for `test_results_vm`'s `noRunner` reason: `nim js` emits
    # `createSignal(CiVoidProc(nil))` as `null.bind(null)`, which throws the
    # moment this VM is constructed (the native lane stays green).
    var noRefresh, noCheckAuth: CiVoidProc
    var noLoadRunDetails, noOpenLog, noCancelRun, noRetryRun: CiRunIdProc
    var noOpenProcessLog: CiProcessLogProc
    var noOpenTrace, noDownloadTrace: CiTraceActionProc
    let onRefresh = createSignal(noRefresh)
    let onCheckAuth = createSignal(noCheckAuth)
    let onLoadRunDetails = createSignal(noLoadRunDetails)
    let onOpenLog = createSignal(noOpenLog)
    let onOpenProcessLog = createSignal(noOpenProcessLog)
    let onOpenTrace = createSignal(noOpenTrace)
    let onDownloadTrace = createSignal(noDownloadTrace)
    let onCancelRun = createSignal(noCancelRun)
    let onRetryRun = createSignal(noRetryRun)

    let availableBranches = createMemo[seq[string]] proc(): seq[string] =
      var seen: seq[string] = @[]
      for r in runs.val:
        if r.branchName.len > 0 and r.branchName notin seen:
          seen.add(r.branchName)
      seen

    let filteredRuns = createMemo[seq[CiRunItem]] proc(): seq[CiRunItem] =
      let projSlug = selectedProjectSlug.val.strip().toLowerAscii()
      let br = branchFilter.val.strip().toLowerAscii()
      let st = statusFilter.val.strip().toLowerAscii()
      let q = searchQuery.val.strip().toLowerAscii()

      # Resolve selected project's repoUrl/id for accurate filtering.
      var targetRepo = ""
      var targetProjId = ""
      if projSlug.len > 0:
        for p in projects.val:
          if p.slug.toLowerAscii() == projSlug or p.id.toLowerAscii() == projSlug:
            targetRepo = p.repositoryUrl
            targetProjId = p.id
            break

      var outRuns: seq[CiRunItem] = @[]
      for r in runs.val:
        if projSlug.len > 0:
          let matchSlug = r.projectSlug.toLowerAscii() == projSlug
          let matchId = targetProjId.len > 0 and r.projectId == targetProjId
          let matchRepo = targetRepo.len > 0 and r.repositoryUrl == targetRepo
          if not (matchSlug or matchId or matchRepo):
            continue
        if br.len > 0 and r.branchName.toLowerAscii() != br:
          continue
        if st.len > 0 and ($r.status).toLowerAscii() != st:
          continue
        if q.len > 0:
          let seqText = "#" & $r.sequenceNumber
          let hay = (seqText & " " & r.label & " " & r.repoShortName & " " &
                     r.branchName & " " & r.headCommitSha).toLowerAscii()
          if q notin hay:
            continue
        outRuns.add(r)
      outRuns

    let narrowBudget = createMemo[CiNarrowBudget] proc(): CiNarrowBudget =
      computeNarrowBudget(panelWidthPx.val)

    let displayRows = createMemo[seq[CiSidebarRow]] proc(): seq[CiSidebarRow] =
      let budget = narrowBudget.val
      let selRun = selectedRunId.val
      let expRuns = expandedRunIds.val
      let procsTbl = runProcesses.val
      let tracesTbl = runTraces.val
      var rows: seq[CiSidebarRow] = @[]

      for r in filteredRuns.val:
        let isExp = r.runId in expRuns
        let rawTitle = if r.label.len > 0: r.label else: r.repoShortName
        let seqPrefix = "#" & $r.sequenceNumber & " "
        let labelMax = max(6, budget.maxPrimaryChars - seqPrefix.len)
        let truncLabel = seqPrefix & truncateEllipsis(rawTitle, labelMax)
        let durText = formatDurationCompact(r.durationSeconds, r.status)
        let brText = truncateEllipsis(r.branchName, budget.maxBranchChars)
        let shaText = if budget.showCommitSha and r.headCommitSha.len > 0:
                        " · " & shortSha(r.headCommitSha)
                      else: ""
        let traces = tracesTbl.getOrDefault(r.runId, @[])
        let effectiveTraceCount = max(r.traceCount, traces.len)
        let traceBadge = if effectiveTraceCount > 0: "● " & $effectiveTraceCount & " trace" &
                            (if effectiveTraceCount == 1: "" else: "s")
                         else: ""
        let estPx = min(budget.innerWidthPx,
          28 + truncLabel.len * 7 + durText.len * 7)

        rows.add(CiSidebarRow(
          kind: csrkRun,
          key: "run:" & r.runId,
          runId: r.runId,
          pid: none(int),
          traceId: if traces.len > 0: some(traces[0].id) else: none(string),
          indentLevel: 0,
          expanded: isExp,
          selected: r.runId == selRun,
          statusKind: r.status,
          statusGlyph: statusGlyph(r.status),
          statusRole: statusRole(r.status),
          primaryLabel: truncLabel,
          secondaryMeta: brText & shaText,
          durationText: durText,
          badgeText: traceBadge,
          fullTooltip: "#" & $r.sequenceNumber & " " & rawTitle & " (" &
                       r.branchName & " @ " & shortSha(r.headCommitSha) &
                       ") — " & $r.status,
          canCancel: r.status in {crsQueued, crsRunning},
          canRetry: r.status in {crsSucceeded, crsFailed, crsCanceled},
          hasTrace: effectiveTraceCount > 0,
          estimatedWidthPx: estPx,
        ))

        if isExp:
          # Row: Open Full Run Log in Editor
          rows.add(CiSidebarRow(
            kind: csrkOpenLogAction,
            key: "log:" & r.runId,
            runId: r.runId,
            pid: none(int),
            traceId: none(string),
            indentLevel: 1,
            expanded: false,
            selected: false,
            statusKind: r.status,
            statusGlyph: "≡",
            statusRole: "muted",
            primaryLabel: truncateEllipsis(
              if r.status == crsRunning: "Open live log in editor" else: "Open run log in editor",
              budget.maxProcessChars + 6),
            secondaryMeta: ciRunLogUri(r.runId),
            durationText: if r.status == crsRunning: "SSE" else: "RO",
            badgeText: "",
            fullTooltip: "Open " & ciRunLogUri(r.runId) & " as a read-only virtual file in the editor",
            canCancel: false,
            canRetry: false,
            hasTrace: false,
            estimatedWidthPx: min(budget.innerWidthPx, budget.innerWidthPx - 8),
          ))

          # Rows: Process tree nodes (when process monitoring captured processes)
          let procs = procsTbl.getOrDefault(r.runId, @[])
          for p in procs:
            let pIndent = min(3, 1 + p.depth)
            let pStatus =
              if p.running: crsRunning
              elif p.exitCode.isSome and p.exitCode.get() == 0: crsSucceeded
              else: crsFailed
            let pBudget = max(8, budget.maxProcessChars - pIndent * 2)
            let pLabel = truncateEllipsis(p.binaryName, pBudget) & " [" & $p.pid & "]"
            let exitTxt =
              if p.running: "run"
              elif p.exitCode.isSome: "exit " & $p.exitCode.get()
              else: "done"
            rows.add(CiSidebarRow(
              kind: csrkProcess,
              key: "proc:" & r.runId & ":" & $p.pid,
              runId: r.runId,
              pid: some(p.pid),
              traceId: p.traceId,
              indentLevel: pIndent,
              expanded: false,
              selected: false,
              statusKind: pStatus,
              statusGlyph: statusGlyph(pStatus),
              statusRole: statusRole(pStatus),
              primaryLabel: pLabel,
              secondaryMeta: truncateEllipsis(p.commandLine, max(10, budget.maxBranchChars + 6)),
              durationText: exitTxt,
              badgeText: if p.traceId.isSome: "trace" else: "",
              fullTooltip: p.commandLine & " (PID " & $p.pid & ")",
              canCancel: false,
              canRetry: false,
              hasTrace: p.traceId.isSome,
              estimatedWidthPx: min(budget.innerWidthPx, budget.innerWidthPx - 4),
            ))

          # Rows: Recorded traces (direct open / download)
          for tr in traces:
            let trLabel = truncateEllipsis(tr.fileName, budget.maxTraceChars)
            let szText = formatBytesCompact(tr.sizeBytes)
            rows.add(CiSidebarRow(
              kind: csrkTrace,
              key: "trace:" & r.runId & ":" & tr.id,
              runId: r.runId,
              pid: tr.pid,
              traceId: some(tr.id),
              indentLevel: 1,
              expanded: false,
              selected: false,
              statusKind: crsSucceeded,
              statusGlyph: "▶",
              statusRole: "running",
              primaryLabel: trLabel,
              secondaryMeta: if tr.pid.isSome: "PID " & $tr.pid.get() & " · Open trace" else: "Open trace in debugger",
              durationText: szText,
              badgeText: "Replay",
              fullTooltip: tr.fileName & " (" & szText & ") — Open directly in CodeTracer",
              canCancel: false,
              canRetry: false,
              hasTrace: true,
              estimatedWidthPx: min(budget.innerWidthPx, budget.innerWidthPx - 4),
            ))
      rows

    let headline = createMemo[string] proc(): string =
      case authState.val
      of casUnauthenticated:
        "Sign in required (mcl auth login)"
      of casError:
        if authError.val.len > 0: authError.val else: "CI authentication error"
      of casUnknown:
        if isLoading.val: "Connecting to CodeTracer CI…" else: "CodeTracer CI"
      of casAuthenticated:
        let list = filteredRuns.val
        if isLoading.val and list.len == 0:
          "Loading CI runs…"
        elif list.len == 0:
          "No CI runs"
        else:
          var runningCount = 0
          var failedCount = 0
          for r in list:
            if r.status == crsRunning: inc runningCount
            elif r.status == crsFailed: inc failedCount
          if runningCount > 0:
            $runningCount & " running · " & $list.len & " runs"
          elif failedCount > 0:
            $failedCount & " failed · " & $list.len & " runs"
          else:
            $list.len & " runs"

    let isEmpty = createMemo[bool] proc(): bool =
      authState.val == casAuthenticated and not isLoading.val and filteredRuns.val.len == 0

    CiPanelVM(
      editorVM: editorVM,
      authState: authState,
      authUser: authUser,
      authProfile: authProfile,
      authError: authError,
      authRemedy: authRemedy,
      tenants: tenants,
      selectedTenantId: selectedTenantId,
      projects: projects,
      selectedProjectSlug: selectedProjectSlug,
      branchFilter: branchFilter,
      statusFilter: statusFilter,
      searchQuery: searchQuery,
      runs: runs,
      selectedRunId: selectedRunId,
      expandedRunIds: expandedRunIds,
      runProcesses: runProcesses,
      runTraces: runTraces,
      runLogs: runLogs,
      runLogSequences: runLogSequences,
      runLogFinal: runLogFinal,
      isLoading: isLoading,
      isStreaming: isStreaming,
      errorMessage: errorMessage,
      panelWidthPx: panelWidthPx,
      availableBranches: availableBranches,
      filteredRuns: filteredRuns,
      narrowBudget: narrowBudget,
      displayRows: displayRows,
      headline: headline,
      isEmpty: isEmpty,
      onRefresh: onRefresh,
      onCheckAuth: onCheckAuth,
      onLoadRunDetails: onLoadRunDetails,
      onOpenLog: onOpenLog,
      onOpenProcessLog: onOpenProcessLog,
      onOpenTrace: onOpenTrace,
      onDownloadTrace: onDownloadTrace,
      onCancelRun: onCancelRun,
      onRetryRun: onRetryRun,
      disposeProc: dispose,
    )
