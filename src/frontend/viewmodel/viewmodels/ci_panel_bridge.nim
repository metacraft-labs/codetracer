## viewmodels/ci_panel_bridge.nim — CTFEAT-M4 (CIP-AREQ2, CIP-AREQ4).
##
## The one data bridge between the headless `CiPanelVM` and CodeTracer CI,
## shared by every front-end (Desktop/Web, GPUI, TUI).
##
## The bridge never speaks HTTP itself. It asks the host to run the real
## `ct ci --json <subcommand>` CLI (`CiCommandRunner`) and reads the JSON that
## command prints, so the panel shows exactly what the terminal shows and
## inherits every rule the CLI enforces: credentials strictly from
## `mcl auth login` (or `MCL_TOKEN`) and the configured CI server
## (`CODETRACER_CI_URL`, the `mcl` profile). Opening a trace is likewise the
## host's job (`CiTraceOpener`): Desktop downloads, imports and loads it in the main
## process; the native hosts run the same `ct ci download` + `ct import`.
##
## Hosts:
##   * Desktop/Web (`ui/ci_panel.nim`): the runner is the
##     `CODETRACER::ci-command` IPC, answered by `index/ci_bridge.nim`, which
##     re-validates the argv with `validateCiBridgeArgs` before spawning `ct`.
##   * GPUI / TUI (`viewmodel/host/native_ci_host.nim`): a child `ct`
##     process per command, polled from the host's loop.
##
## Pure Nim (no OS, no DOM): compiles on Native C, JS and WASM, and is tested
## headlessly with a scripted runner (`tests/unit/test_ci_panel_bridge.nim`).

import std/[json, tables]

import isonim/core/signals

import ./ci_bridge_contract
import ./ci_panel_vm
import ./editor_vm

export ci_bridge_contract

type
  CiCommandDone* = proc(res: CiCommandResult) {.closure.}
  CiCommandRunner* = proc(args: seq[string]; onDone: CiCommandDone) {.closure.}
    ## Runs `ct ci <args>` and calls `onDone` once with its stdout and exit
    ## status. `args` always satisfy `validateCiBridgeArgs`.
  CiTraceOpener* = proc(runId, traceId: string) {.closure.}

  CiPendingRequests* = ref object
    ## The commands a renderer asked another process to run and has no answer
    ## for yet. Each callback is called once: with the answer, or with why
    ## none came.
    last: int
    waiting: Table[int, CiCommandDone]

  CiPanelBridge* = ref object
    vm*: CiPanelVM
    runCommand: CiCommandRunner
    openTraceHook: CiTraceOpener
    downloadTraceHook: CiTraceOpener
    generation: int
      ## Bumped by every refresh; answers of an older refresh are dropped.
    detailsRequested*: seq[string]
      ## Run ids whose details were asked for, in order (tests read it).

proc newCiPendingRequests*(): CiPendingRequests =
  CiPendingRequests(waiting: initTable[int, CiCommandDone]())

proc add*(p: CiPendingRequests; onDone: CiCommandDone): int =
  ## Keeps `onDone` and returns the request's id.
  inc p.last
  p.waiting[p.last] = onDone
  p.last

proc settle*(p: CiPendingRequests; id: int; res: CiCommandResult): bool =
  ## Answers request `id`. False, with nothing called, for an id that is
  ## unknown or was already settled.
  if not p.waiting.hasKey(id):
    return false
  let onDone = p.waiting[id]
  p.waiting.del(id)
  onDone(res)
  true

proc pendingCount*(p: CiPendingRequests): int = p.waiting.len

proc parseTenantsJson*(j: JsonNode): seq[CiTenantItem] =
  if j.isNil or j.kind != JObject or not j.hasKey("tenants") or
     j["tenants"].kind != JArray:
    return @[]
  for t in j["tenants"]:
    result.add CiTenantItem(
      tenantId: t{"tenantId"}.getStr(t{"id"}.getStr("")),
      slug: t{"slug"}.getStr(""),
      displayName: t{"displayName"}.getStr(""),
      role: t{"role"}.getStr(""))

# ---------------------------------------------------------------------------
# The bridge
# ---------------------------------------------------------------------------

proc loadRunDetails*(b: CiPanelBridge; runId: string)

proc applyRuns(b: CiPanelBridge; gen: int; res: CiCommandResult) =
  if gen != b.generation:
    return
  let vm = b.vm
  let j = parseCiJson(res.stdout)
  if res.error.len > 0 or res.exitCode != 0 or j.isNil:
    if isUnauthenticated(res, j):
      vm.setUnauthenticated(
        if not j.isNil: j{"message"}.getStr("Sign in with mcl auth login to view CodeTracer CI runs.")
        else: "Sign in with mcl auth login to view CodeTracer CI runs.")
    else:
      vm.errorMessage.val = failureMessage(res, j, "runs")
      vm.isLoading.val = false
    return
  vm.setRuns(parseRunsJson(j))
  # Expanded runs keep their details current across a refresh.
  for runId in vm.expandedRunIds.val:
    b.loadRunDetails(runId)

proc refresh*(b: CiPanelBridge) =
  ## Re-reads who is signed in (`ct ci whoami`) and then the organization's
  ## runs (`ct ci runs`). An answer of an older refresh is ignored.
  inc b.generation
  let gen = b.generation
  let vm = b.vm
  vm.isLoading.val = true
  vm.errorMessage.val = ""
  b.runCommand(ciWhoamiArgs(), proc(res: CiCommandResult) =
    if gen != b.generation:
      return
    let j = parseCiJson(res.stdout)
    if isUnauthenticated(res, j):
      let defaultMsg = "Sign in with mcl auth login to view CodeTracer CI runs."
      let msg = if not j.isNil: j{"message"}.getStr(defaultMsg) else: defaultMsg
      let remedy = if not j.isNil: j{"remedy"}.getStr(MclLoginHintText) else: MclLoginHintText
      vm.setUnauthenticated(if msg.len > 0: msg else: defaultMsg,
                            if remedy.len > 0: remedy else: MclLoginHintText)
      return
    if res.error.len > 0 or res.exitCode != 0 or j.isNil:
      vm.setAuthError(failureMessage(res, j, "whoami"))
      return
    let user =
      if j{"displayName"}.getStr("").len > 0: j{"displayName"}.getStr("")
      else: j{"email"}.getStr("")
    vm.setAuthenticated(user, j{"profile"}.getStr("default"), parseTenantsJson(j))
    vm.isLoading.val = true
    b.runCommand(ciRunsArgs(vm.selectedTenantId.val), proc(runsRes: CiCommandResult) =
      b.applyRuns(gen, runsRes)))

proc loadRunDetails*(b: CiPanelBridge; runId: string) =
  ## Loads a run's process tree, traces and log, each as its own `ct ci`
  ## call, and re-fills any log tab of the run that is already open.
  if not isCiUuid(runId):
    return
  b.detailsRequested.add runId
  let vm = b.vm
  b.runCommand(ciProcessesArgs(runId), proc(res: CiCommandResult) =
    let j = parseCiJson(res.stdout)
    # A run without process monitoring has no tree; that is not an error.
    if res.error.len == 0 and res.exitCode == 0 and not j.isNil:
      vm.setRunProcesses(runId, parseProcessTreeJson(runId, j))
      vm.refreshOpenLogTabs(runId))
  b.runCommand(ciTracesArgs(runId), proc(res: CiCommandResult) =
    let j = parseCiJson(res.stdout)
    if res.error.len == 0 and res.exitCode == 0 and not j.isNil:
      vm.setRunTraces(runId, parseTracesJson(runId, j))
      vm.refreshOpenLogTabs(runId))
  b.runCommand(ciLogsArgs(runId), proc(res: CiCommandResult) =
    let j = parseCiJson(res.stdout)
    if res.error.len == 0 and res.exitCode == 0 and not j.isNil:
      let parsed = parseLogChunksJson(j)
      vm.setRunLogs(runId, parsed.lines, parsed.nextSequence, parsed.isFinal)
      vm.refreshOpenLogTabs(runId)
    else:
      vm.errorMessage.val = failureMessage(res, j, "logs"))

proc ensureRunDetails*(b: CiPanelBridge; runId: string) =
  ## Loads a run's details unless its log and traces are already held.
  let vm = b.vm
  if vm.runLogs.val.hasKey(runId) and vm.runTraces.val.hasKey(runId):
    vm.refreshOpenLogTabs(runId)
  else:
    b.loadRunDetails(runId)

proc openTrace*(b: CiPanelBridge; runId, traceId: string) =
  if not validateCiTraceRef(runId, traceId):
    b.vm.errorMessage.val = "Not a CI trace reference: " & runId & " / " & traceId
    return
  if b.openTraceHook != nil:
    b.openTraceHook(runId, traceId)

proc runAction(b: CiPanelBridge; args: seq[string]; what: string) =
  b.runCommand(args, proc(res: CiCommandResult) =
    let j = parseCiJson(res.stdout)
    if res.error.len > 0 or res.exitCode != 0:
      b.vm.errorMessage.val = failureMessage(res, j, what)
    b.refresh())

proc bindEditorVM*(b: CiPanelBridge) =
  ## Routes the CI log tab's "Open Trace" button to the trace opener. Called
  ## on install and again whenever the panel is given another editor.
  let editor = b.vm.editorVM
  if editor.isNil:
    return
  editor.onOpenTraceFromVirtualFile.val = proc(runId, traceId: string) =
    b.openTrace(runId, traceId)

proc installCiPanelBridge*(vm: CiPanelVM;
                           runCommand: CiCommandRunner;
                           traceOpener: CiTraceOpener;
                           traceDownloader: CiTraceOpener = nil): CiPanelBridge =
  ## Installs the bridge's hooks on `vm`. A host log opener already set on
  ## `onOpenLog` / `onOpenProcessLog` (Desktop mounts the editor tab there)
  ## keeps running first; the bridge then makes sure the run's log is loaded.
  ## Does not start a refresh: the host calls `refresh` once it is ready.
  let b = CiPanelBridge(vm: vm, runCommand: runCommand,
                        openTraceHook: traceOpener,
                        downloadTraceHook: if traceDownloader != nil: traceDownloader
                                           else: traceOpener)
  vm.onRefresh.val = proc() = b.refresh()
  vm.onCheckAuth.val = proc() = b.refresh()
  vm.onLoadRunDetails.val = proc(runId: string) = b.loadRunDetails(runId)
  let hostOpenLog = vm.onOpenLog.val
  vm.onOpenLog.val = proc(runId: string) =
    if hostOpenLog != nil:
      hostOpenLog(runId)
    b.ensureRunDetails(runId)
  let hostOpenProcessLog = vm.onOpenProcessLog.val
  vm.onOpenProcessLog.val = proc(runId: string; pid: int) =
    if hostOpenProcessLog != nil:
      hostOpenProcessLog(runId, pid)
    b.ensureRunDetails(runId)
  vm.onOpenTrace.val = proc(runId, traceId: string) = b.openTrace(runId, traceId)
  vm.onDownloadTrace.val = proc(runId, traceId: string) =
    if validateCiTraceRef(runId, traceId) and b.downloadTraceHook != nil:
      b.downloadTraceHook(runId, traceId)
  vm.onCancelRun.val = proc(runId: string) =
    if isCiUuid(runId): b.runAction(ciCancelArgs(runId), "cancel")
  vm.onRetryRun.val = proc(runId: string) =
    if isCiUuid(runId): b.runAction(ciRetryArgs(runId), "retry")
  b.bindEditorVM()
  b
