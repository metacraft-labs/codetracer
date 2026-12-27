## sdk/stop_loader.nim
##
## `StopLoader` — what a front-end loads when the debugger stops, decided once,
## in the SDK (Shared-DOM-Front-Ends.md D1; Headless-SDK-Front-Ends HSF-S1).
##
## Before it, each front-end decided for itself. The web's per-stop
## `ct/load-locals` came from `StateVM`'s effect and its answer was read by the
## legacy `StateComponent`, outside the ViewModel layer; the terminal and GPUI
## switched that effect off (`localsLoadedByHost`) and sent their own blocking
## request from `native_host.loadStopPanes`, with a second decoder. This module
## is the one sender and the one place an answer is applied, over the injected
## `BackendService`, so it runs unchanged on every transport.
##
## WHAT IS LOADED PER STOP, BY PANE (`StopPane`):
##
## | Pane                  | Request                          | Applied by |
## | --------------------- | -------------------------------- | ---------- |
## | `spLocals`            | `ct/load-locals`, the GUI's budgets (`localsLoadArgs`) and the state pane's watch list | `ReplayDataStore.adoptLocalsAnswer`, against the stop it was SENT at (PLAT-29): a refusal, a failure or a dropped answer writes the loading state only for a request whose key the loader still holds for the pane (`sentFor`; the key names the stop, the watch list and the budget, so a newer request with the same key holds it as well, and a request with another key, closing the pane or a process switch lets go of it until that key is sent again), and an answer to one whose key it no longer holds, asked at the stop still on screen, is applied and marks the locals loaded, as before; the loader itself clears rows loaded at another tick when a request whose key it holds at the stop is refused or fails; and `StateVM.updateOriginSummaries` |
## | `spCallStackFallback` | `stackTrace`, only when the recording has no call trace | `CalltraceVM.fallbackStack` (PLAT-47) |
## | `spFlow`              | `ct/load-flow` with the `call` query at the stop, once per stop and view granularity (`FlowVM.flowMode`) | `FlowVM.applyFlowUpdate` (`FlowVM.requestWindow`) |
## | `spDiffFlow`          | `ct/load-flow` with `flowMode: diff`, ONCE per session, when the session has a diff (`FlowVM.diffSession`) | `FlowVM.applyDiffFlowUpdate` (`FlowVM.requestDiffFlow`) |
## | `spLowLevelCode`      | `ct/load-asm-function` for the function the stop is in (`ReplayDataStore.asmFunction`, from `stop`: the C-level location for Nim), while a front-end shows the pane (`LowLevelCodeVM.shown`), over the side's own connection (`ReplayDataStore.directBackend`) | `LowLevelCodeVM.applyAsmAnswer` |
##
## The locals are the Electron GUI's behaviour, which is the reference
## (SDF-AREQ7): one request per stop identity and watch list, at 3000/50/7.
## The call-stack fallback has NO GUI counterpart — the GUI sends no
## `stackTrace` — and is a native-front-end feature (PLAT-47); a host that does
## not show it simply does not open that pane. The flow window is the inline
## flow every editor draws (Shared-DOM-Front-Ends D7.4 (b)): the desktop's
## Monaco overlay, the terminal's and GPUI's, from the one window `FlowVM`
## holds. The call-trace window is still issued by its ViewModel's own effect;
## it moves here with the viewport contract (HSF-V1).
##
## A pane that is not open is not loaded (`setPaneOpen`). A load is issued once
## per stop: a second `loadStop` at the same stop and watch list sends nothing,
## unless the previous attempt failed (UI-Data-Loading-Guidelines Pattern 5).
## A following loader makes that second `loadStop` when a move is reported at
## the stop it is already at (`ReplayDataStore.stopReported`), so a load that
## failed is retried by moving there again: once per stop, so a pane that
## keeps failing is not re-sent on every report of the same stop.
##
## TWO WAYS TO DRIVE IT. `follow` installs an effect that loads on every stop
## and watch-list change — what a reactive host wants (the SDK default, see
## `DebuggerSession`). A host with its own refresh loop (the terminal and GPUI,
## whose loop decides when a stop has settled) calls `loadStop` instead, and on
## a native transport drains the platform callbacks after it; see
## `native_host.loadStopPanes`.
##
## ON A MIRROR. A session that mirrors another (`sync/mirror_session`: a
## `ct host` page) takes what the primary's loader loaded with the primary's
## batches, and its own loader asks nothing (`mayIssueBackendCommands`). The
## exception is a pane whose state the side showing it keeps for itself
## (`mirror_session.HostedPageOwnedSignals`, `MirrorLoadedPanes`): the
## low-level code on a `ct host` page. A
## mirror loads those itself, over its own connection to the replay, with a
## loader made `direct` (`mirror_session.useDirectBackend`). The primary's
## loader sends nothing for them meanwhile: nobody shows the pane there.
##
## Works on both the C and JS backends.

import std/[json, strutils]

import isonim/core/[signals, computation, owner, graph, batch, async_compat]
import isonim/viewmodel

import ../backend/backend_service
import ../collab/runtime_role
import ../session_vm
import ../store/[replay_data_store, types, stop_timeline, locals_answer]
import ../viewmodels/[state_vm, calltrace_vm, flow_vm, low_level_code_vm]

type
  StopPane* = enum
    ## A consumer of per-stop data, as far as loading is concerned.
    spLocals
      ## The state pane and the editor's inline values: `ct/load-locals`.
    spFlow
      ## The flow window of the call the debugger is in — every editor's inline
      ## flow and the flow pane: `ct/load-flow`, once per stop and view
      ## granularity.
    spCallStackFallback
      ## The call-trace pane's call STACK, shown when the recording has no
      ## call trace (PLAT-47). Native front-ends only.
    spDiffFlow
      ## The trace diff's flow, for a session started with a diff. Not a
      ## per-stop load: the diff flow covers the recording's changed lines,
      ## so it is asked for once, whatever the stop. Open on every host; it
      ## sends nothing unless `FlowVM.diffSession` is set.
    spLowLevelCode
      ## The low-level code pane: the listing of the function the debugger is
      ## in, once per stop. Open on every host; it sends nothing while no
      ## front-end shows the pane (`LowLevelCodeVM.shown`) or the move named
      ## no function.

  PaneLoadStatus* = enum
    plsNone       ## nothing issued for the current stop
    plsInFlight   ## issued, not answered
    plsApplied    ## answered and applied to the current stop
    plsDropped    ## answered after the debugger moved on; not applied
    plsFailed     ## the backend refused or the transport failed

  StopLoader* = ref object of ViewModel
    ## The per-stop loads of one session.
    session*: SessionViewModel
    openPanes*: Signal[set[StopPane]]
    status*: array[StopPane, Signal[PaneLoadStatus]]
      ## What happened to each pane's load for the stop it was last issued at.
    sentFor: array[StopPane, string]
      ## The key (stop identity and watch list) each pane's load was last
      ## issued for; "" when nothing is held.
    localsAskedFor: string
      ## The stop and watch list of the last `ct/load-locals`.
    localsAskedBudget: int
      ## That load's budget: what the session holds, or is about to, for them.
    following: bool
    retriedFor: array[StopPane, string]
      ## The key a failed load was last retried at because the stop was
      ## reported again (`loadStop`'s `sameStopReport`): one such retry per
      ## pane and stop, so a pane that keeps failing cannot be re-sent on
      ## every report of a stop the debugger never left.
    timedOutAt: array[StopPane, string]
      ## The key a load failed at by getting no answer within the transport's
      ## timeout (`FlowVM.lastCallFlowTimedOut`): the backend may still be
      ## working on it, so a report of the same stop does not retry it.
    followedStop: string
    followedReports: int
      ## The stop identity and `ReplayDataStore.stopReported` the following
      ## effect last ran with, to tell a report at the same stop apart from a
      ## new stop or a watch-list change.
    owner: OwnerBase
      ## The loader's reactive root, so `follow`'s effect is disposed with it.
    direct: bool
      ## The loader of a mirror's own panes (`MirrorLoadedPanes`): it loads
      ## although the session's role is a mirror's, over the store's
      ## `directBackend`.

const
  DefaultStopPanes* = {spLocals, spFlow, spDiffFlow, spLowLevelCode}
    ## What the Electron GUI loads: the locals and the flow window on every
    ## stop, a diff session's diff flow once, and the low-level code while it
    ## is shown.
  MirrorLoadedPanes* = {spLowLevelCode}
    ## The panes whose answer only the side that shows them keeps — a
    ## `ct host` page owns their ViewModel (`mirror_session
    ## .HostedPageOwnedSignals`) — so that a mirror loads them itself
    ## (`createStopLoader`'s `direct`).
  CallStackFallbackLevels* = 400
    ## Frames asked for by the call-stack fallback — the native hosts'
    ## `RecordingCalltraceLevels`.

proc claimLocalsLoading*(store: ReplayDataStore) =
  ## Make the stop loader the session's one `ct/load-locals` sender: `StateVM`'s
  ## own per-stop request stands down (`localsLoadedByHost`). Must run BEFORE
  ## the `StateVM` is constructed, because its effect sends on its first run.
  store.localsLoadedByHost = true

proc createStopLoader*(session: SessionViewModel;
                       panes: set[StopPane] = DefaultStopPanes;
                       direct = false): StopLoader =
  ## A loader over `session`, with `panes` open. Passive: it sends nothing
  ## until `loadStop` or `follow`.
  ##
  ## `direct`: the loader of a mirror's own panes, which loads them over the
  ## store's `directBackend` although the session is a mirror. Only
  ## `MirrorLoadedPanes` may be open in it: any other pane's answer is the
  ## primary's, and arrives with its batches.
  doAssert not session.isNil and not session.store.isNil,
    "StopLoader requires a SessionViewModel with a store"
  doAssert not direct or panes <= MirrorLoadedPanes,
    "a direct StopLoader loads only the panes a mirror keeps itself"
  session.store.claimLocalsLoading()
  withViewModel proc(dispose: proc()): StopLoader =
    var status: array[StopPane, Signal[PaneLoadStatus]]
    for p in StopPane:
      status[p] = createSignal(plsNone)
    StopLoader(
      session: session,
      openPanes: createSignal(panes),
      status: status,
      owner: getOwner(),
      disposeProc: dispose,
      direct: direct,
    )

proc watchList(l: StopLoader): seq[string] =
  if l.session.stateVM.isNil: @[] else: l.session.stateVM.watchExpressions.val

proc localsBudget(l: StopLoader): int =
  ## The value budget the state pane's viewport calls for.
  if l.session.stateVM.isNil: LocalsCountBudget
  else: localsCountBudgetFor(l.session.stateVM.viewport.val)

proc localsRequestKey(l: StopLoader): string =
  ## The stop and watch list: a change of either makes the values held stale.
  stopIdentityOf(l.session.store.debugger.val) & "\x02" &
    l.watchList().join("\x1f")

proc localsBudgetToAsk(l: StopLoader): int =
  ## The pane's budget, but never less than was already asked for at this
  ## stop (Viewport-Driven-Loading Q2): a shorter pane shows fewer of the
  ## values held and has nothing new to ask.
  ##
  ## Going by the pane alone is a feedback loop. A load shows the State pane's
  ## loading indicator, which is taller than a row, so the pane loses a row
  ## and its budget changes; the answer hides the indicator and the pane gets
  ## the row back. Each of those would ask again, for as long as the indicator
  ## keeps crossing a row boundary.
  result = l.localsBudget()
  if l.localsRequestKey() == l.localsAskedFor:
    result = max(result, l.localsAskedBudget)

proc stopKey(l: StopLoader; pane: StopPane): string =
  ## What makes two loads of `pane` the same request.
  let store = l.session.store
  result = stopIdentityOf(store.debugger.val)
  case pane
  of spLocals:
    result.add "\x02" & l.watchList().join("\x1f") & "\x02" & $l.localsBudgetToAsk()
  of spCallStackFallback:
    # The fallback is a fact about the stop AND about whether the recording
    # gave a call trace: a section that arrives (or is cleared) at the same
    # stop changes what the pane must show.
    result.add "\x02" & $(store.calltrace.lines.val.len > 0)
  of spFlow:
    # Once per stop and view granularity. Nothing to ask before the debugger
    # has a tick (the engine has no window for "no position").
    let flow = l.session.flowVM
    if flow.isNil or store.debugger.val.rrTicks == 0'u64:
      result = ""
    else:
      result.add "\x02" & $flow.flowMode.val
  of spDiffFlow:
    # The same key at every stop: the diff flow is asked for once. A
    # session that is not a diff session holds no key, and asks nothing.
    let flow = l.session.flowVM
    result = if flow.isNil or not flow.diffSession.val: "" else: "diff"
  of spLowLevelCode:
    # Nothing to ask while the pane is not shown or the move named no
    # function; otherwise once per stop and function.
    let vm = l.session.lowLevelCodeVM
    let fn = store.asmFunction
    if vm.isNil or not vm.shown.val or (fn.key.len == 0 and fn.path.len == 0) or
       vm.generatedAtStop.val != "":
      # (The last: a generated-code listing is in the pane. It follows the
      # stop itself, GCL-D28 — `generated_code.followStopWithGeneratedC` —
      # and the machine code would replace it.)
      result = ""
    else:
      result.add "\x02" & fn.path & "\x1f" & fn.name & "\x1f" & fn.key

proc mayLoad(l: StopLoader): bool =
  ## A collaboration follower renders the leader's answers and asks nothing,
  ## except for the panes it keeps itself (`direct`).
  not l.session.isNil and not l.session.store.isNil and
    (l.direct or mayIssueBackendCommands(l.session.runtimeRole))

proc settle(l: StopLoader; pane: StopPane; key: string;
            outcome: PaneLoadStatus) =
  ## Record `outcome` for the load issued at `key`, unless a newer load of the
  ## same pane has been issued since — its status is the one that matters.
  if l.sentFor[pane] != key:
    return
  if outcome == plsFailed:
    l.sentFor[pane] = ""  # a later `loadStop` at this stop retries
  l.status[pane].val = outcome

proc loadLocals(l: StopLoader; key: string) =
  let store = l.session.store
  let ticks = store.debugger.val.rrTicks
  let budget = l.localsBudgetToAsk()
  l.localsAskedFor = l.localsRequestKey()
  l.localsAskedBudget = budget
  let args = store.localsLoadArgs(ticks, l.watchList(), countBudget = budget)
  let requestedAt = store.stopStamp()
  let loader = l
  proc clearRowsOfAnotherTick() =
    ## A request whose key the loader holds at this stop was refused or
    ## failed. Rows loaded at another tick are not this stop's, so they go
    ## rather than stand in for it; rows loaded at this tick stay. This is the loader's
    ## rule: the store's (`adoptLocalsAnswer`) leaves the rows as they are.
    if store.locals.loadedForRRTicks.val != ticks:
      store.locals.locals.val = @[]
      store.locals.watches.val = @[]
  store.locals.loadingState.val = lsLoading
  onComplete(store.backend.send("ct/load-locals", args),
    onSuccess = proc(resp: JsonNode) =
      let isCurrent = loader.sentFor[spLocals] == key
      var answer =
        if responseSucceeded(resp): localsAnswerOf(responseBody(resp))
        else: LocalsAnswer()
      answer.requestedAt = requestedAt
      if not answer.ok and isCurrent:
        clearRowsOfAnotherTick()
      let outcome =
        case store.adoptLocalsAnswer(answer, ticks, isCurrent)
        of lvRefused: plsFailed
        of lvDropped: plsDropped
        of lvApplied: plsApplied
      if outcome == plsApplied and not loader.session.stateVM.isNil:
        loader.session.stateVM.updateOriginSummaries(answer.origins)
      loader.settle(spLocals, key, outcome),
    onError = proc(message: string) =
      if loader.sentFor[spLocals] == key:
        clearRowsOfAnotherTick()
        store.locals.loadingState.val = lsError
      loader.settle(spLocals, key, plsFailed))

proc loadCallStackFallback(l: StopLoader; key: string) =
  let vm = l.session.calltraceVM
  if vm.isNil:
    l.settle(spCallStackFallback, key, plsApplied)
    return
  if l.session.store.calltrace.lines.val.len > 0:
    # A recording WITH a call trace pays nothing; a stale fallback is cleared.
    if vm.fallbackStack.val.len > 0:
      vm.fallbackStack.val = newSeq[string]()
    l.settle(spCallStackFallback, key, plsApplied)
    return
  let loader = l
  onComplete(l.session.store.backend.send("stackTrace", %*{
      "threadId": 1, "startFrame": 0, "levels": CallStackFallbackLevels}),
    onSuccess = proc(resp: JsonNode) =
      if not responseSucceeded(resp):
        vm.fallbackStack.val = newSeq[string]()
        loader.settle(spCallStackFallback, key, plsFailed)
        return
      var names: seq[string] = @[]
      for f in responseBody(resp){"stackFrames"}.getElems:
        names.add f{"name"}.getStr("")
      vm.fallbackStack.val = names
      loader.settle(spCallStackFallback, key, plsApplied),
    onError = proc(message: string) =
      vm.fallbackStack.val = newSeq[string]()
      loader.settle(spCallStackFallback, key, plsFailed))

proc loadFlow(l: StopLoader; key: string) =
  ## The stop's flow window (`FlowVM.requestWindow`).
  let loader = l
  let flow = l.session.flowVM
  l.session.flowVM.requestWindow(proc(applied: bool) =
    if not applied and flow.lastCallFlowTimedOut and
        loader.sentFor[spFlow] == key:
      loader.timedOutAt[spFlow] = key
    loader.settle(spFlow, key, if applied: plsApplied else: plsFailed))

proc loadDiffFlow(l: StopLoader; key: string) =
  ## The trace diff's flow (`FlowVM.requestDiffFlow`): `ct/load-flow` with the
  ## `diff` query, answered on the `ct/updated-flow` event.
  let loader = l
  l.session.flowVM.requestDiffFlow(proc(applied: bool) =
    loader.settle(spDiffFlow, key, if applied: plsApplied else: plsFailed))

proc loadLowLevelCode(l: StopLoader; key: string) =
  ## The listing of the function the debugger is in. A refusal is shown in
  ## the pane: an empty listing would read as a function with no code.
  let vm = l.session.lowLevelCodeVM
  let fn = l.session.store.asmFunction
  let loader = l
  vm.beginListingLoad()
  # Over the connection of the side that shows the pane: a mirror's own
  # (`MirrorLoadedPanes`), the session's backend everywhere else.
  onComplete(l.session.store.directBackend.send("ct/load-asm-function",
                                                asmFunctionArgs(fn)),
    onSuccess = proc(resp: JsonNode) =
      if loader.sentFor[spLowLevelCode] != key or
         vm.generatedAtStop.val.len > 0:
        return  # the debugger moved on, or a generated listing replaced it
      if not responseSucceeded(resp):
        vm.setErrorMessage("the low-level code of " & fn.name &
          " could not be loaded: " &
          resp{"message"}.getStr("the engine refused the request"))
        loader.settle(spLowLevelCode, key, plsFailed)
        return
      vm.applyAsmAnswer(responseBody(resp), fn)
      loader.settle(spLowLevelCode, key, plsApplied),
    onError = proc(message: string) =
      if loader.sentFor[spLowLevelCode] == key:
        vm.setErrorMessage("the low-level code of " & fn.name &
          " could not be loaded: " & message)
      loader.settle(spLowLevelCode, key, plsFailed))

proc loadStop*(l: StopLoader; sameStopReport = false) =
  ## Issue each open pane's load for the stop the store is at, once per stop.
  ## `sameStopReport`: the call is for a move reported at the stop the store
  ## already held; a load that FAILED at this stop is then retried once, and
  ## not again until the debugger has been somewhere else.
  ## On a transport whose futures settle through the platform callback queue
  ## (std `asyncdispatch`), the answers are applied when that queue is
  ## drained (`drainPlatformCallbacks`).
  if l.isNil or not l.mayLoad():
    return
  let open = l.openPanes.val
  for pane in StopPane:
    if pane notin open:
      continue
    let key = l.stopKey(pane)
    if l.sentFor[pane] == key:
      continue
    if sameStopReport and l.status[pane].val == plsFailed:
      if l.retriedFor[pane] == key or l.timedOutAt[pane] == key:
        continue
      l.retriedFor[pane] = key
    l.sentFor[pane] = key
    l.status[pane].val = plsInFlight
    if key.len == 0:
      # Nothing to load for this pane in this session (`spDiffFlow` outside a
      # diff session). Clear any stale locals loading state so the UI never
      # pins "Loading..." when no request will be sent.
      if pane == spLocals and not l.session.isNil and not l.session.store.isNil and
         l.session.store.locals.loadingState.val == lsLoading:
        l.session.store.locals.loadingState.val = lsIdle
      continue
    case pane
    of spLocals: l.loadLocals(key)
    of spFlow: l.loadFlow(key)
    of spCallStackFallback: l.loadCallStackFallback(key)
    of spDiffFlow: l.loadDiffFlow(key)
    of spLowLevelCode: l.loadLowLevelCode(key)

proc paneSettled*(l: StopLoader; pane: StopPane): bool =
  ## Whether `pane` holds its answer for the stop the store is at NOW: its load
  ## was issued for this stop and answered (applied, dropped or failed), or
  ## the stop has nothing to load for it, or the pane is closed. A capture
  ## waits on this before reading a frame that draws the pane, since a flow
  ## window can take seconds to arrive after the move.
  if l.isNil or pane notin l.openPanes.val:
    return true
  let key = l.stopKey(pane)
  if l.sentFor[pane] != key:
    return false          # not yet issued for this stop
  key.len == 0 or l.status[pane].val in {plsApplied, plsDropped, plsFailed}

proc reload*(l: StopLoader; pane: StopPane) =
  ## Load `pane` for the current stop even if it was already loaded there —
  ## for a host that knows the answer may have changed without the stop
  ## changing. Does nothing for a pane that is not open.
  if l.isNil or pane notin l.openPanes.val:
    return
  l.sentFor[pane] = ""
  l.loadStop()

proc resetForProcessSwitch*(l: StopLoader) =
  ## Forget cached per-stop load keys after switching active process in a
  ## multi-process session so the next move in the newly selected process
  ## always loads fresh locals/flow/stack without hitting stale keys.
  if l.isNil:
    return
  for p in StopPane:
    l.sentFor[p] = ""
    l.retriedFor[p] = ""
    l.timedOutAt[p] = ""
    l.status[p].val = plsNone
  l.localsAskedFor = ""
  l.localsAskedBudget = 0
  l.followedStop = ""

proc setPaneOpen*(l: StopLoader; pane: StopPane; open: bool) =
  ## Open or close `pane`. Opening it while following loads it for the
  ## current stop; closing it forgets what was loaded, so reopening at the
  ## same stop loads again.
  var panes = l.openPanes.val
  if open == (pane in panes):
    return
  if open: panes.incl pane else: panes.excl pane
  if not open:
    l.sentFor[pane] = ""
    l.status[pane].val = plsNone
    if pane == spLocals and not l.session.isNil and not l.session.store.isNil and
       l.session.store.locals.loadingState.val == lsLoading:
      l.session.store.locals.loadingState.val = lsIdle
  l.openPanes.val = panes

proc follow*(l: StopLoader) =
  ## Load on every stop, watch-list change and pane opening, from now on.
  ## Idempotent. The effect is owned by the loader's root, so `dispose` ends
  ## it.
  if l.isNil or l.following:
    return
  l.following = true
  let loader = l
  runWithOwner(l.owner, proc() =
    createEffect proc() =
      # The reads that subscribe: the stop, the watch list, the open panes
      # and, for the call-stack fallback, the call trace's presence.
      let stop = stopIdentityOf(loader.session.store.debugger.val)
      # A move to the stop the debugger is already at: retries what failed
      # there once (`settle` forgets a failed load's key), sends nothing else.
      let reports = loader.session.store.stopReported.val
      let sameStopReport =
        stop == loader.followedStop and reports != loader.followedReports
      loader.followedStop = stop
      loader.followedReports = reports
      discard loader.watchList()
      discard loader.localsBudget()
      if spCallStackFallback in loader.openPanes.val:
        discard loader.session.store.calltrace.lines.val.len > 0
      # The flow window is per view granularity too.
      if spFlow in loader.openPanes.val and not loader.session.flowVM.isNil:
        discard loader.session.flowVM.flowMode.val
      # A host may mark the session as a diff after it attached.
      if spDiffFlow in loader.openPanes.val and
         not loader.session.flowVM.isNil:
        discard loader.session.flowVM.diffSession.val
      # The low-level code is asked for when the pane is shown, and for the
      # function each move reports.
      if spLowLevelCode in loader.openPanes.val and
         not loader.session.lowLevelCodeVM.isNil:
        discard loader.session.lowLevelCodeVM.shown.val
        discard loader.session.lowLevelCodeVM.generatedAtStop.val
        discard loader.session.store.stop.val
      untrack(proc() = loader.loadStop(sameStopReport)))
