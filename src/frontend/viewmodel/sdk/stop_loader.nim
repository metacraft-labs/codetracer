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
## | `spLocals`            | `ct/load-locals`, the GUI's budgets (`localsLoadArgs`) and the state pane's watch list | `ReplayDataStore.adoptLocalsAnswer`, against the stop it was SENT at (PLAT-29): dropped when the debugger has moved since; the loader itself clears rows loaded at another tick when the pane's current load is refused or fails; and `StateVM.updateOriginSummaries` |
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
## unless the previous attempt failed (UI-Data-Loading-Guidelines Pattern 5),
## which asks the same question again (`refresh`).
## A following loader makes that second `loadStop` when a move is reported at
## the stop it is already at (`ReplayDataStore.stopReported`), so a load that
## failed is retried by moving there again: once per stop, so a pane that
## keeps failing is not re-sent on every report of the same stop.
##
## WHICH ANSWER COUNTS. Each pane's load is an async value
## (`isonim/services/async_value`) whose question is the key of what the pane
## needs at this stop: the stop identity, and for the locals the watch list and
## the budget (`stopKey`). Asking another question replaces the pane's load,
## and the answer of a replaced load is never applied, whatever it says and
## whenever it arrives. So a return to a stop before the first visit's answer
## lands (A, then B, then A again) asks again, and the first visit's answer,
## although it answers an equal question, neither ends the return's load nor
## overwrites what the return's answer showed. Closing a pane or a process
## switch withdraws its question the same way. The service calls report
## through callbacks (`onComplete`, `FlowVM.requestWindow`), adapted with
## `fromCallbacks`, which drops every call made for a load that is no longer
## current; a pane's `status` is derived from its value.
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


import std/[json, options, strutils]

import isonim/core/[signals, computation, owner, graph, batch, async_compat]
import isonim/viewmodel
import isonim/services/[async_value, callbacks, streams]

# `StopLoader.status` holds memos; their readers read them with `val`.
export computation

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
    ## What happened to a pane's load, as `StopLoader.status` derives it from
    ## the pane's async value.
    plsNone       ## nothing asked: the pane is closed, or has nothing to load
    plsInFlight   ## asked, not answered
    plsApplied    ## answered and applied to the current stop
    plsDropped    ## answered after the debugger moved on; not applied
    plsFailed     ## the backend refused or the transport failed

  StopLoader* = ref object of ViewModel
    ## The per-stop loads of one session.
    session*: SessionViewModel
    openPanes*: Signal[set[StopPane]]
    status*: array[StopPane, Memo[PaneLoadStatus]]
      ## What happened to each pane's current load, derived from its value.
    asked: array[StopPane, Signal[Option[string]]]
      ## Each pane's question: the key (`stopKey`) of what it needs at this
      ## stop, `none` when it asks nothing (closed, nothing to load, or
      ## after a process switch).
    loads: array[StopPane, AsyncValue[PaneLoadStatus]]
      ## Each pane's load. Its call sends the pane's request and applies the
      ## answer; asking another question replaces it, and the answer of a
      ## replaced load is never applied (`fromCallbacks`' `wrap`).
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
    sendRaised: ref CatchableError
      ## What the transport raised while a pane's request was being sent,
      ## until the call that asked it raises it (`raiseSendError`). A load
      ## runs inside `fromCallbacks`' install, which turns anything raised
      ## into a failed load; the host must still see a raising transport's
      ## error, as it is: the terminal hosts' stdio backend raises
      ## `DapStalledError` when the replay server stops answering and
      ## `DapInterruptedError` when the user interrupts the wait. A load
      ## runs within the call that asks it, also from `follow`'s effect,
      ## whose error isonim raises from the write that moved the debugger.
      ## Only a host that asks inside its own `batch` defers the load past
      ## the call; that load fails its pane without raising, and what it
      ## left is cleared by the next call rather than raised there.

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

proc paneLoad(l: StopLoader; pane: StopPane): AsyncValue[PaneLoadStatus]
proc statusOf(l: StopLoader; pane: StopPane): Memo[PaneLoadStatus]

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
    let l = StopLoader(
      session: session,
      openPanes: createSignal(panes),
      owner: getOwner(),
      disposeProc: dispose,
      direct: direct,
    )
    for p in StopPane:
      l.asked[p] = createSignal(none(string))
      l.loads[p] = l.paneLoad(p)
      l.status[p] = l.statusOf(p)
    l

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

proc settle(sink: Sink[PaneLoadStatus]; outcome: PaneLoadStatus) =
  ## End the load `sink` belongs to with `outcome`: a refusal or a failure
  ## fails the value (`plsFailed`), anything else is its answer.
  if outcome == plsFailed:
    sink.fail("the pane's load failed")
  else:
    sink.emit(outcome)
    sink.finish()

proc loadLocals(l: StopLoader; sink: Sink[PaneLoadStatus]) =
  ## `ct/load-locals` for the stop the store is at, its watch list and
  ## budget. Called only for the pane's current load, and its callbacks run
  ## only while it still is (`sink.wrap`), so the answer is always the
  ## current request's own: the store's rule (`adoptLocalsAnswer`) is told
  ## so, and still drops an answer for a stop the debugger has left.
  let store = l.session.store
  let ticks = store.debugger.val.rrTicks
  let budget = l.localsBudgetToAsk()
  l.localsAskedFor = l.localsRequestKey()
  l.localsAskedBudget = budget
  let args = store.localsLoadArgs(ticks, l.watchList(), countBudget = budget)
  let requestedAt = store.stopStamp()
  let loader = l
  proc clearRowsOfAnotherTick() =
    ## The pane's current request was refused or failed. Rows loaded at
    ## another tick are not this stop's, so they go rather than stand in
    ## for it; rows loaded at this tick stay. This is the loader's rule: the
    ## store's (`adoptLocalsAnswer`) leaves the rows as they are.
    if store.locals.loadedForRRTicks.val != ticks:
      store.locals.locals.val = @[]
      store.locals.watches.val = @[]
  proc failed(message: string) =
    clearRowsOfAnotherTick()
    store.locals.loadingState.val = lsError
    sink.settle(plsFailed)
  store.locals.loadingState.val = lsLoading
  let sending =
    try: store.backend.send("ct/load-locals", args)
    except CatchableError as e:
      # A transport that raises instead of answering: the pane fails, and
      # the error goes on to the host (`paneLoad`).
      failed(e.msg)
      raise
  onComplete(sending,
    onSuccess = sink.wrap(proc(resp: JsonNode) =
      var answer =
        if responseSucceeded(resp): localsAnswerOf(responseBody(resp))
        else: LocalsAnswer()
      answer.requestedAt = requestedAt
      if not answer.ok:
        clearRowsOfAnotherTick()
      let outcome =
        case store.adoptLocalsAnswer(answer, ticks, isCurrent = true)
        of lvRefused: plsFailed
        of lvDropped: plsDropped
        of lvApplied: plsApplied
      if outcome == plsApplied and not loader.session.stateVM.isNil:
        loader.session.stateVM.updateOriginSummaries(answer.origins)
      sink.settle(outcome)),
    onError = sink.wrap(failed))

proc loadCallStackFallback(l: StopLoader; sink: Sink[PaneLoadStatus]) =
  ## The call stack, for a recording with no call trace (PLAT-47). An answer
  ## is written only while its load is current, so a late answer about a
  ## stop since left is never shown at this one.
  let vm = l.session.calltraceVM
  if vm.isNil:
    sink.settle(plsApplied)
    return
  if l.session.store.calltrace.lines.val.len > 0:
    # A recording WITH a call trace pays nothing; a stale fallback is cleared.
    if vm.fallbackStack.val.len > 0:
      vm.fallbackStack.val = newSeq[string]()
    sink.settle(plsApplied)
    return
  proc failed(message: string) =
    vm.fallbackStack.val = newSeq[string]()
    sink.settle(plsFailed)
  let sending =
    try: l.session.store.backend.send("stackTrace", %*{
        "threadId": 1, "startFrame": 0, "levels": CallStackFallbackLevels})
    except CatchableError as e:
      failed(e.msg)   # as for the locals
      raise
  onComplete(sending,
    onSuccess = sink.wrap(proc(resp: JsonNode) =
      if not responseSucceeded(resp):
        vm.fallbackStack.val = newSeq[string]()
        sink.settle(plsFailed)
        return
      var names: seq[string] = @[]
      for f in responseBody(resp){"stackFrames"}.getElems:
        names.add f{"name"}.getStr("")
      vm.fallbackStack.val = names
      sink.settle(plsApplied)),
    onError = sink.wrap(failed))

proc loadFlow(l: StopLoader; key: string; sink: Sink[PaneLoadStatus]) =
  ## The stop's flow window (`FlowVM.requestWindow`). A replaced load's
  ## report (the engine's "superseded" refusal of it, for one) is not this
  ## load's outcome, and is ignored.
  let loader = l
  let flow = l.session.flowVM
  flow.requestWindow(sink.wrap(proc(applied: bool) =
    if not applied and flow.lastCallFlowTimedOut:
      loader.timedOutAt[spFlow] = key
    sink.settle(if applied: plsApplied else: plsFailed)))

proc loadDiffFlow(l: StopLoader; sink: Sink[PaneLoadStatus]) =
  ## The trace diff's flow (`FlowVM.requestDiffFlow`): `ct/load-flow` with the
  ## `diff` query, answered on the `ct/updated-flow` event.
  l.session.flowVM.requestDiffFlow(sink.wrap(proc(applied: bool) =
    sink.settle(if applied: plsApplied else: plsFailed)))

proc loadLowLevelCode(l: StopLoader; sink: Sink[PaneLoadStatus]) =
  ## The listing of the function the debugger is in. A refusal is shown in
  ## the pane: an empty listing would read as a function with no code. Only
  ## the current load's answer or refusal reaches the pane.
  let vm = l.session.lowLevelCodeVM
  let fn = l.session.store.asmFunction
  proc failed(message: string) =
    vm.setErrorMessage("the low-level code of " & fn.name &
      " could not be loaded: " & message)
    sink.settle(plsFailed)
  vm.beginListingLoad()
  # Over the connection of the side that shows the pane: a mirror's own
  # (`MirrorLoadedPanes`), the session's backend everywhere else.
  let sending =
    try: l.session.store.directBackend.send("ct/load-asm-function",
                                            asmFunctionArgs(fn))
    except CatchableError as e:
      failed(e.msg)   # as for the locals
      raise
  onComplete(sending,
    onSuccess = sink.wrap(proc(resp: JsonNode) =
      if vm.generatedAtStop.val.len > 0:
        return  # a generated listing replaced it
      if not responseSucceeded(resp):
        vm.setErrorMessage("the low-level code of " & fn.name &
          " could not be loaded: " &
          resp{"message"}.getStr("the engine refused the request"))
        sink.settle(plsFailed)
        return
      vm.applyAsmAnswer(responseBody(resp), fn)
      sink.settle(plsApplied)),
    onError = sink.wrap(failed))

proc paneLoad(l: StopLoader; pane: StopPane): AsyncValue[PaneLoadStatus] =
  ## `pane`'s load: an async value whose question is `asked[pane]`. Each
  ## call sends the pane's request for the stop the store is at when it is
  ## made, through `fromCallbacks`, so every callback of a load that was
  ## replaced since (by another question, an equal one asked again, a closed
  ## pane or a process switch) does nothing.
  let loader = l
  createAsyncStream[Option[string], PaneLoadStatus, PaneLoadStatus](
    input = proc(): Option[string] = loader.asked[pane].val,
    call = proc(question: Option[string]): ServiceStream[PaneLoadStatus] =
      let key = question.get
      fromCallbacks[PaneLoadStatus](proc(
          sink: Sink[PaneLoadStatus]): Uninstall =
        try:
          case pane
          of spLocals: loader.loadLocals(sink)
          of spFlow: loader.loadFlow(key, sink)
          of spCallStackFallback: loader.loadCallStackFallback(sink)
          of spDiffFlow: loader.loadDiffFlow(sink)
          of spLowLevelCode: loader.loadLowLevelCode(sink)
        except CatchableError as e:
          # The pane's own error path has run; `fromCallbacks` would only
          # fail the load, so the error is kept for the call that asked.
          loader.sendRaised = e
          raise
        nil),
    init = proc(question: Option[string]): PaneLoadStatus = plsNone,
    fold = proc(acc: var PaneLoadStatus; chunk: PaneLoadStatus) =
      acc = chunk)

proc statusOf(l: StopLoader; pane: StopPane): Memo[PaneLoadStatus] =
  ## `pane`'s status, derived from its question and its value.
  let loader = l
  createMemo(proc(): PaneLoadStatus =
    let load = loader.loads[pane]
    if loader.asked[pane].val.isNone: plsNone
    elif load.inFlight: plsInFlight
    elif load.status == AsyncStatus.failed: plsFailed
    else: load.val)

proc ask(l: StopLoader; pane: StopPane; key: string; sameStopReport: bool) =
  ## Ask `pane`'s question `key`: a new question replaces the load in
  ## progress; the question already asked is asked again only when its load
  ## failed (a later `loadStop` at the stop retries), once per stop for a
  ## report of the stop already held, and never after a timeout there.
  if key.len == 0:
    # Nothing to load for this pane in this session (`spDiffFlow` outside a
    # diff session): no question. Clear any stale locals loading state so
    # the UI never pins "Loading..." when no request will be sent.
    l.asked[pane].val = none(string)
    if pane == spLocals and l.session.store.locals.loadingState.val == lsLoading:
      l.session.store.locals.loadingState.val = lsIdle
    return
  if l.asked[pane].val != some(key):
    l.asked[pane].val = some(key)
    return
  if l.status[pane].val != plsFailed:
    return
  if sameStopReport:
    if l.retriedFor[pane] == key or l.timedOutAt[pane] == key:
      return
    l.retriedFor[pane] = key
  l.loads[pane].refresh(pending = true)

proc raiseSendError(l: StopLoader) =
  ## Raise what the transport raised while the last question was asked
  ## (`sendRaised`), once.
  if not l.sendRaised.isNil:
    let e = l.sendRaised
    l.sendRaised = nil
    raise e

proc loadStop*(l: StopLoader; sameStopReport = false) =
  ## Ask each open pane's question for the stop the store is at, once per
  ## stop. `sameStopReport`: the call is for a move reported at the stop the
  ## store already held; a load that FAILED at this stop is then retried
  ## once, and not again until the debugger has been somewhere else.
  ## On a transport whose futures settle through the platform callback queue
  ## (std `asyncdispatch`), the answers are applied when that queue is
  ## drained (`drainPlatformCallbacks`).
  ##
  ## A transport that RAISES while a pane's request is sent (the terminal
  ## hosts' stdio backend, on a stall or an interrupt) fails that pane, and
  ## its error comes out of this call as it is; no later pane is asked at
  ## this stop. A later call at the same stop asks the failed pane again.
  if l.isNil or not l.mayLoad():
    return
  l.sendRaised = nil   # not this call's (see `sendRaised`)
  let open = l.openPanes.val
  for pane in StopPane:
    if pane in open:
      l.ask(pane, l.stopKey(pane), sameStopReport)
      l.raiseSendError()

proc paneSettled*(l: StopLoader; pane: StopPane): bool =
  ## Whether `pane` holds its answer for the stop the store is at NOW: its load
  ## was asked for this stop and answered (applied or dropped), or the stop
  ## has nothing to load for it, or the pane is closed. A failed load is not
  ## settled: a later `loadStop` retries it. A capture waits on this before
  ## reading a frame that draws the pane, since a flow window can take
  ## seconds to arrive after the move.
  if l.isNil or pane notin l.openPanes.val:
    return true
  let key = l.stopKey(pane)
  if key.len == 0:
    return l.asked[pane].val.isNone
  l.asked[pane].val == some(key) and
    l.status[pane].val in {plsApplied, plsDropped}

proc reload*(l: StopLoader; pane: StopPane) =
  ## Load `pane` for the current stop even if it was already loaded there —
  ## for a host that knows the answer may have changed without the stop
  ## changing. Does nothing for a pane that is not open.
  if l.isNil or pane notin l.openPanes.val or not l.mayLoad():
    return
  l.sendRaised = nil   # as in `loadStop`
  let key = l.stopKey(pane)
  if key.len > 0 and l.asked[pane].val == some(key):
    l.loads[pane].refresh(pending = true)
    l.raiseSendError()   # as from `loadStop`
  else:
    l.loadStop()

proc resetForProcessSwitch*(l: StopLoader) =
  ## Forget cached per-stop load keys after switching active process in a
  ## multi-process session so the next move in the newly selected process
  ## always loads fresh locals/flow/stack without hitting stale keys.
  if l.isNil:
    return
  for p in StopPane:
    l.asked[p].val = none(string)
    l.retriedFor[p] = ""
    l.timedOutAt[p] = ""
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
    l.asked[pane].val = none(string)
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
      # there once, sends nothing else.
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
