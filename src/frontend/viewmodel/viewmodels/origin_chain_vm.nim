## viewmodels/origin_chain_vm.nim
##
## OriginChainVM — ViewModel for Value Origin Tracking (M4).
##
## Holds reactive state for:
## - the active chain in the dedicated side panel,
## - the per-request loading flag (cancellable),
## - the set of variable rows expanded in the State Pane,
## - the breadcrumb stack of `(variable, step)` queries the user
##   navigated through,
## - the list of chains pinned by the user (mirrored into the
##   scratchpad VM via `onPinChain`),
## - the batched placeholder fill state for `ct/originSummary`
##   (debounce timer, pending tokens, in-flight flag),
## - the user preferences for the ubiquitous origin badge.
##
## Spec references:
## - §3.2.1 inline badge      — `expandedOrigins`, `iconClassForTerminator`.
## - §3.2.2 expanded chain    — `activeChain`, `onShowOrigin`, `onPushBreadcrumb`.
## - §3.2.3 ubiquitous badge  — `placeholderFillQueue`, `pendingFillTimer`.
## - §3.3 navigation          — `breadcrumbStack`, `onSeekToHop`.
## - §3.5 scratchpad          — `pinnedChains`, `onPinChain`.
## - §3.7 preferences         — `preferences`.
## - §5.3 DAP request         — issued via `BackendService.send("ct/originChain", …)`.
## - §5.3.2 lazy fill         — issued via `BackendService.send("ct/originSummary", …)`.
##
## The requests go over the store's `directBackend`: this ViewModel's state
## is the host's own and is not mirrored, so on a `ct host` page, whose store
## is a mirror's over an inert backend, they take the page's connection to
## the replay (`ReplayDataStore.navigationBackend`); elsewhere that is the
## store's `backend`.
##
## Headless test posture (per the milestones-file Introduction): tests
## drive the real backend whenever possible. Pure VM-state tests run
## against the existing `MockBackendService` which records every command;
## the wire shape is asserted on a real db-backend in
## `src/db-backend/tests/origin_viewmodel_test.rs`.

import std/[json, options, sets, sequtils, hashes, tables]

import isonim/core/[signals, computation, owner, async_compat]
from isonim/core/batch import batch
import isonim/services/[actions, async_value]
import isonim/viewmodel

import ../backend/backend_service
import ../store/[replay_data_store, types]
from ../store/stop_timeline import stopIdentityOf
import origin_chain_types
import ./action_sink

type
  RowChain* = object
    ## A State-pane row's origin chain and the stop it was asked at
    ## (`stop_timeline.stopIdentityOf`).
    stop*: string
    chain*: OriginChain

  ChainQuestion = object
    ## One question of the side panel.
    asking: int
      ## Which asking of the panel's this is: the same question asked again
      ## is asked of the engine again.
    expression: string
    stepId: int64
      ## The step the engine walks back from; -1 is the current stop.
    maxHops: int
    stop: string
      ## The stop it was asked at (`stop_timeline.stopIdentityOf`).

  PanelChain = ref object
    ## The side panel's question and the engine's answer to it. Behind a
    ## `ref`, not fields of the ViewModel: every `Signal` field of a
    ## ViewModel is mirrored (`sync/synced_signals`), and a mirror that
    ## received the question would ask the engine itself. A mirror is told
    ## the outcome: `loading`, `activeChain` and `refusal`.
    question: Signal[Option[ChainQuestion]]
      ## `none` when nothing is asked: before the first question, after a
      ## cancel, and while the panel shows something no question of the
      ## engine's answers (a pixel's refusal, an earlier breadcrumb's chain).
    asked: int
      ## How many questions were asked (`ChainQuestion.asking`).
    timedOut: bool
      ## The transport gave the question up unanswered. The engine may still
      ## be walking, and its answer then comes as an event (`applyLateChain`).
    listening: bool
      ## The ViewModel hears the engine's chain events (`listenForLateChain`).
    answer: AsyncValue[JsonNode]
      ## The engine's answer. Its settle hook (`panelQuestionSettled`) is
      ## the one writer of an answer; the answer to a question that was
      ## replaced or dropped, or that arrives after the ViewModel is
      ## disposed, never reaches it.

  OriginChainVM* = ref object of ViewModel
    ## Reactive state for Value Origin Tracking. Used by the State Pane
    ## (inline badge + in-row expansion), the dedicated side-panel
    ## component (`isonim_origin_chain.nim`), the Scratchpad pinned
    ## entries, the omniscience-flow overlay, and the editor hover
    ## card.
    store*: ReplayDataStore

    # -- Mutable state --
    activeChain*: Signal[Option[OriginChain]]
      ## The chain rendered in the dedicated side panel + the in-row
      ## expansion of the last-clicked badge.
    refusal*: Signal[string]
      ## Why the side panel's latest question has no chain, shown there in
      ## place of one; "" when it is not refused: the engine's reason, that
      ## it did not answer in time, or that a Visual Replay pixel's question
      ## has no back end to answer it (`onShowPixelOrigin`). The next question
      ## clears it.
    loading*: Signal[bool]
      ## The side panel's question is being asked. A signal, and not derived
      ## from the answer's value, because a mirror has only the signals.
    pinnedChains*: Signal[seq[OriginChain]]
      ## Chains the user pinned via the "Pin chain" affordance. Each
      ## entry is also pushed into the scratchpad VM as a
      ## `ScratchpadChainEntry` so the Scratchpad pane reflects pins.
    expandedOrigins*: Signal[HashSet[VariableId]]
      ## Set of variable rows whose in-row chain is currently
      ## expanded. The State Pane subscribes to this signal to decide
      ## per row whether to render the in-row hop list.
    breadcrumbStack*: Signal[seq[BreadcrumbEntry]]
      ## Per-session navigation history. Each `onShowOrigin` push adds
      ## an entry; the side-panel renders them as clickable
      ## breadcrumbs (spec §3.3).
    breadcrumbChains: seq[Option[OriginChain]]
      ## The chain each breadcrumb's query was answered with, by position in
      ## `breadcrumbStack`, so going back to a breadcrumb shows what the user
      ## saw there (`onSelectBreadcrumb`). An entry is `none` until its answer
      ## arrives; a stack set from elsewhere (a collab mirror) has no chains,
      ## and its breadcrumbs are asked again instead.
    breadcrumbStops: seq[string]
      ## The stop each breadcrumb's question was asked at, by position ("" when
      ## not known: a stack set or pushed from elsewhere). A question "at the
      ## current stop" (`stepId` -1) asked again at the same stop is the same
      ## question, so it adds no breadcrumb (`onShowOrigin`, #1031).
    breadcrumbRefusals: seq[string]
      ## The refusal each breadcrumb's question was answered with, by
      ## position, "" for one that was not refused: going back to a refused
      ## breadcrumb (a pixel's) shows its refusal again rather than asking the
      ## engine about a variable that is not one.
    preferences*: Signal[OriginPreferences]
      ## User-mutable badge / chain preferences (spec §3.7).
    placeholderFillQueue*: Signal[seq[string]]
      ## Pending placeholder tokens awaiting a batched
      ## `ct/originSummary` request (spec §3.2.3 batch fill).
    summaryFill: Action[seq[string], JsonNode]
      ## Reads one batch of `placeholderFillQueue`, one at a time.
    inFlightSummary*: Memo[bool]
      ## True while a batched `ct/originSummary` request is in flight.
    panel: PanelChain
      ## The side panel's question to the engine and its answer.
    rowChains*: Signal[Table[string, RowChain]]
      ## The chain of each State-pane row, by variable name, with the stop it
      ## was asked at: what the in-row block draws (spec §3.2.1). Every
      ## current-stop answer (`stepId` -1) lands here, whichever entry point
      ## asked, so expanding one row never empties another, and a chain asked
      ## at another stop is never drawn as this stop's (`rowChainAt`).
    rowChainsAskedStop: string
    rowChainsAsked: HashSet[string]
      ## The rows `loadRowChain` has asked about at `rowChainsAskedStop`, so a
      ## row is asked once per stop however often it is expanded or its
      ## summaries arrive. Reset when the stop changes.
    lastResolvedSummaries*: Signal[Table[string, OriginSummary]]
      ## Token → resolved-summary cache populated by responses to
      ## `ct/originSummary`. The State Pane subscribes and replaces
      ## `[?]` pills with the filled badge once the entry appears.
    continuing*: Signal[HashSet[string]]
      ## The chains being continued now (spec §5.3.1, "continue tracing"),
      ## by `continuationKey`: a row's variable name, or the side panel's.
      ## A chain is continued once at a time; its button says so meanwhile.
    sidePanelOpen*: Signal[bool]
      ## Whether the dedicated Origin Chain side panel (spec §3.2.2
      ## "Show in side panel" + §8.1) is currently visible. The host
      ## mounts ``ui/isonim_origin_chain.nim::renderPanelDom`` into a
      ## floating overlay when both this AND ``activeChain`` are
      ## populated; Esc / "close" affordances clear it.

    # -- Wiring --
    actionSink*: ActionSink
      ## A MIRROR's sink (`sync/mirror_session`): a hop clicked in a mirrored
      ## side panel is sought by the primary, whose connection to the replay
      ## the mirror does not have (a VS Code panel's webview).
    onSeekProc*: proc(stepId: int64; location: Location)
      ## Optional bridge installed by the host so `onSeekToHop` can
      ## reuse the existing `ct/history-jump` / `ct/goto-ticks` wiring.
    hasEngine*: proc(): bool
      ## Whether the host's session has an engine to ask, for a host whose
      ## sessions may have none (a dataset review, a stopped replay): it
      ## drops their requests. Nil: it always has one.
    onPinChainProc*: proc(chain: OriginChain)
      ## Bridge to `ScratchpadVM.addChain`, installed by
      ## `origin_chain_bridges.wireOriginChainBridges` (which `ui/state.nim`
      ## calls). Nil only in a host that has not wired the VM.
    onSwitchProcessProc*: proc(recordingId: string)
      ## Optional bridge installed by `state.nim` to forward
      ## breadcrumb-chip clicks into `SessionViewModel.onSwitchProcess`
      ## per spec §14.8. The chip click handler also dispatches a
      ## seek via `onSeekProc` to the span's first hop so the editor
      ## scrolls to the recording entry point in the same gesture.

# ---------------------------------------------------------------------------
# Internal helpers
# ---------------------------------------------------------------------------

proc encodeLocation(loc: Location): JsonNode =
  ## Mirror the location field shape used by `ct/load-history` (the
  ## existing payload the backend already accepts).
  %*{
    "path": loc.file,
    "line": loc.line,
    "column": loc.column,
    "sourceGeneration": loc.sourceGeneration,
    "sourceDigest": loc.sourceDigest,
  }

proc derivePreferences(vm: OriginChainVM; key: string;
                       updater: proc(p: var OriginPreferences)) =
  ## Apply a mutation to the preferences signal. `key` is recorded in
  ## the comment so future telemetry can correlate writes with the
  ## spec preference name.
  ## (Pure setter — the actual persistence path goes through the
  ## already-existing settings layer; the VM only tracks the
  ## in-memory value.)
  discard key
  var prefs = vm.preferences.val
  updater(prefs)
  vm.preferences.val = prefs

# ---------------------------------------------------------------------------
# Actions
# ---------------------------------------------------------------------------

proc applySummaryResponse*(vm: OriginChainVM; tokens: openArray[string];
                           summaries: openArray[OriginSummary])
proc recordRowChain(vm: OriginChainVM; expression, stop: string;
                    chain: OriginChain)
proc forgetRowRequest(vm: OriginChainVM; expression, stop: string)
proc onCancelLoad*(vm: OriginChainVM)
proc rememberBreadcrumbChain(vm: OriginChainVM; chain: OriginChain)
proc listenForLateChain(vm: OriginChainVM)

proc engineMissing(vm: OriginChainVM): bool =
  ## Whether the host says there is no engine to ask (`hasEngine`).
  not vm.hasEngine.isNil and not vm.hasEngine()

proc refusalText*(vm: OriginChainVM): string =
  ## The side panel's refusal (`refusal`), "" when there is none. Reactive.
  ## A VM assembled field by field (a test's, a host's partial mirror) may
  ## carry no `refusal` signal: it has none to show.
  if vm.refusal.isNil: "" else: vm.refusal.val

proc setRefusal(vm: OriginChainVM; text: string) =
  ## Set the side panel's refusal; a VM built without the signal gets one
  ## when there is a refusal to show, and needs none to clear it.
  if vm.refusal.isNil:
    if text.len > 0:
      vm.refusal = createSignal(text)
  else:
    vm.refusal.val = text

const
  UnsupportedTraceKindCode = 6103
    ## The engine's `originErrorCode` for a trace kind it cannot walk (§5.3).
  ChainUnsupportedText* = "Not yet supported for this trace kind"
    ## What the side panel says then (spec §10), with a link to
    ## `OriginDocsUrl`. The engine's own sentence follows it: the engine
    ## answers with this code also when a walk it supports fails.
  OriginDocsUrl* =
    "https://docs.codetracer.com/usage_guide/value-origin-tracking/" &
      "#per-language-coverage"
    ## The public list of what each recorder supports. With the slash: the
    ## address without it is a redirect stub.
  ChainAskingText* = "Tracing the value…"
    ## What the side panel says while its question is asked.
  ChainUnansweredText* =
    "The debugger did not answer in time. Ask again to retry."
  NoEngineText* =
    "No debugger is running in this tab, so there is nothing to ask."
  ChainRefusedText* = "The debugger refused the question, without saying why."

proc responseMessage(response: JsonNode): string =
  ## The DAP error message of a failed response; "" when it has none.
  if not response.isNil and response.kind == JObject and
      response.hasKey("message") and response["message"].kind == JString:
    response["message"].getStr
  else:
    ""

proc chainRefusalText(response: JsonNode): string =
  ## Why `response`, which holds no chain, holds none. The engine says it in
  ## the body (`dap_handler.send_origin_error`), which is all the desktop's
  ## transport passes on, and in the envelope, which the others pass on too.
  ## An engine error of another kind may leave both empty.
  let body = responseBody(response)
  if body{"timedOut"}.getBool(false):
    return ChainUnansweredText
  if body{"originErrorCode"}.getInt == UnsupportedTraceKindCode:
    let said = responseMessage(body)
    return ChainUnsupportedText & (if said.len > 0: ": " & said else: "")
  result = responseMessage(body)
  if result.len == 0:
    result = responseMessage(response)
  if result.len == 0:
    result = ChainRefusedText

proc requestRowChain(vm: OriginChainVM; expression: string) =
  ## Send the State-pane row `expression`'s `ct/originChain` (spec §5.3),
  ## about the current stop. Its answer is kept as that row's chain AT THE
  ## STOP IT WAS ASKED AT (`rowChains`), so a late one is never drawn as
  ## another stop's.
  let args = originChainArgs(
    expression = expression,
    stepId = -1,
    maxHops = vm.preferences.val.defaultMaxHops,
  )
  let askedAt = stopIdentityOf(vm.store.debugger.val)
  let vmRef = vm
  async_compat.onComplete(vm.store.directBackend.send("ct/originChain", args),
    onSuccess = proc(response: JsonNode) =
      let body = responseBody(response)
      if responseSucceeded(response) and body.hasKey("hops"):
        vmRef.recordRowChain(expression, askedAt, parseOriginChain(body))
      else:
        vmRef.forgetRowRequest(expression, askedAt),
    onError = proc(message: string) =
      vmRef.forgetRowRequest(expression, askedAt))

proc askPanelChain(vm: OriginChainVM; expression: string; stepId: int64) =
  ## Ask the engine for the side panel's chain: `expression`, asked about
  ## `stepId`, the step the engine walks back from. -1 is the current stop;
  ## a caller asking about another moment (a history entry, a hop) passes
  ## that step. The question replaces the one before it, whose answer is
  ## then not wanted any more, and the chain or refusal shown goes with it:
  ## it answered another question.
  if vm.panel.isNil:
    return
  inc vm.panel.asked
  vm.panel.timedOut = false
  if vm.engineMissing:
    batch(proc() =
      vm.activeChain.val = none(OriginChain)
      vm.setRefusal(NoEngineText)
      vm.loading.val = false
      vm.panel.question.val = none(ChainQuestion))
    return
  let question = ChainQuestion(
    asking: vm.panel.asked,
    expression: expression,
    stepId: stepId,
    maxHops: vm.preferences.val.defaultMaxHops,
    stop: stopIdentityOf(vm.store.debugger.val))
  batch(proc() =
    vm.activeChain.val = none(OriginChain)
    vm.setRefusal("")
    vm.loading.val = true
    vm.panel.question.val = some(question))

proc showPanelChain(vm: OriginChainVM; chain: OriginChain) =
  ## Show `chain` in the side panel: it answers the latest breadcrumb.
  batch(proc() =
    vm.activeChain.val = some(chain)
    vm.setRefusal("")
    vm.loading.val = false
    vm.rememberBreadcrumbChain(chain))

proc answerPanelQuestion(vm: OriginChainVM; question: ChainQuestion;
                         chain: OriginChain) =
  ## `chain` answers the side panel's question. Asked about the current
  ## stop, it is also that row's chain at the stop it was asked at.
  if question.stepId < 0:
    vm.recordRowChain(question.expression, question.stop, chain)
  vm.showPanelChain(chain)

proc panelQuestionSettled(vm: OriginChainVM; question: ChainQuestion;
                          outcome: Outcome[JsonNode]) =
  ## The engine answered the side panel's question, refused it, or could not
  ## be asked. A refusal of the engine's is not kept with the breadcrumb, as
  ## a pixel's is: going back to that breadcrumb asks again.
  if vm.panel.question.value.isNone:
    # The engine's event answered it first, inside the send
    # (`applyChainEvent`).
    return
  var reason = ""
  case outcome.kind
  of OutcomeKind.answered:
    let body = responseBody(outcome.value)
    if responseSucceeded(outcome.value) and body.hasKey("hops"):
      vm.answerPanelQuestion(question, parseOriginChain(body))
      return
    reason = chainRefusalText(outcome.value)
    if body{"timedOut"}.getBool(false):
      vm.panel.timedOut = true
      vm.listenForLateChain()
  of OutcomeKind.failed:
    reason = if outcome.error.len > 0: outcome.error else: ChainRefusedText
  of OutcomeKind.interrupted, OutcomeKind.refused:
    return
  vm.setRefusal(reason)
  vm.loading.val = false

proc onShowOrigin*(vm: OriginChainVM; expression: string; location: Location;
                   stepId: int64 = -1) =
  ## "Show value origin" — the State-Pane right-click menu, the command
  ## palette, the `origin(expr)` watch: dispatch a `ct/originChain` request
  ## (spec §5.3) for `expression` at `(location, stepId)` and, per spec §3.1 /
  ## §3.2.2 + M4 deliverable §9, open the dedicated Origin Chain side panel
  ## and push a breadcrumb, so the user sees the navigation even before the
  ## response arrives.
  ##
  ## `location` is where the value is SHOWN — the source position the State
  ## pane's row belongs to — and does not change the question.
  ##
  ## The origin badge's in-place fetch is `loadRowChain`, which touches
  ## neither the side panel nor its breadcrumb trail.
  ##
  ## Asking again the question the top breadcrumb already asks — the same
  ## variable at the same step, or at the current stop from the same stop —
  ## adds no breadcrumb (#1031): the trail lists the different questions the
  ## user went through (spec §3.3). The chain is still asked again.
  if vm.store.isNil or vm.store.directBackend.isNil:
    return
  vm.sidePanelOpen.val = true
  let askedAt = stopIdentityOf(vm.store.debugger.val)
  var stack = vm.breadcrumbStack.val
  let depth = stack.len
  let sameAsTop =
    depth > 0 and stack[^1].variableName == expression and
      stack[^1].stepId == stepId and
      (stepId >= 0 or
        (depth <= vm.breadcrumbStops.len and
          vm.breadcrumbStops[depth - 1].len > 0 and
          vm.breadcrumbStops[depth - 1] == askedAt))
  if not sameAsTop:
    stack.add(BreadcrumbEntry(variableName: expression, stepId: stepId))
    vm.breadcrumbStack.val = stack
    vm.breadcrumbStops.setLen(stack.len)
    vm.breadcrumbStops[stack.len - 1] = askedAt
    if vm.breadcrumbChains.len >= stack.len:
      vm.breadcrumbChains.setLen(stack.len - 1)
  # A refusal left at this depth by a stack popped elsewhere is not this
  # question's.
  if vm.breadcrumbRefusals.len >= stack.len:
    vm.breadcrumbRefusals.setLen(stack.len - 1)
  vm.askPanelChain(expression, stepId)

proc refuseSidePanel(vm: OriginChainVM; reason: string) =
  ## Answer the side panel's latest question (its top breadcrumb) with
  ## `reason` instead of a chain: no chain is shown, and a question still
  ## asked of the engine is an earlier one, so it is dropped.
  vm.onCancelLoad()
  vm.activeChain.val = none(OriginChain)
  vm.setRefusal(reason)
  let depth = vm.breadcrumbStack.val.len
  if depth > 0:
    vm.breadcrumbRefusals.setLen(depth)
    vm.breadcrumbRefusals[depth - 1] = reason

proc onShowPixelOrigin*(vm: OriginChainVM; query: PixelOriginQuery) =
  ## "Show value origin" on a Visual Replay pixel (a Pixel History entry,
  ## `PixelHistoryVM.showValueOriginForEntry`): where the colour that draw
  ## call wrote to the pixel came from in the recorded program's values.
  ## Like `onShowOrigin`, it opens the side panel and pushes a breadcrumb —
  ## naming the pixel — so the user sees which question was asked.
  ##
  ## The answer needs a bridge from the pixel back to the recorded program's
  ## values, which no back end provides yet, so the panel REFUSES BY NAME
  ## (`pixelOriginRefusalText`): this recording has no CPU-side origin for
  ## the pixel. It never shows a made-up chain. THIS IS THE SEAM: when such a
  ## back end exists, it answers here instead of `refuseSidePanel`, and only
  ## a recording with no CPU-side origin for the pixel keeps the refusal.
  vm.sidePanelOpen.val = true
  var stack = vm.breadcrumbStack.val
  stack.add(BreadcrumbEntry(variableName: pixelOriginLabel(query), stepId: -1))
  vm.breadcrumbStack.val = stack
  if vm.breadcrumbStops.len >= stack.len:
    vm.breadcrumbStops.setLen(stack.len - 1)
  if vm.breadcrumbChains.len >= stack.len:
    vm.breadcrumbChains.setLen(stack.len - 1)
  vm.refuseSidePanel(pixelOriginRefusalText(query))

proc onShowCellOrigin*(vm: OriginChainVM; query: CellOriginQuery;
                       resolvedChain: Option[OriginChain] = none(OriginChain)) =
  ## "Show value origin" on a Terminal Output cell write (a Cell History entry,
  ## `CellHistoryVM.showValueOriginForEntry`, Terminal-Output-Pane.md §5.3).
  ## Mirrors `onShowPixelOrigin` 1-to-1: opens the side panel and pushes a
  ## breadcrumb `cell <col>, <row> event <e>`. When `resolvedChain` is provided
  ## (Level 2 provenance resolved), displays that chain; otherwise refuses by
  ## name (`cellOriginRefusalText`) — never a fake chain.
  vm.sidePanelOpen.val = true
  var stack = vm.breadcrumbStack.val
  stack.add(BreadcrumbEntry(variableName: cellOriginLabel(query),
                            stepId: int64(query.eventIndex)))
  vm.breadcrumbStack.val = stack
  if vm.breadcrumbStops.len >= stack.len:
    vm.breadcrumbStops.setLen(stack.len - 1)
  if vm.breadcrumbChains.len >= stack.len:
    vm.breadcrumbChains.setLen(stack.len - 1)
  if vm.breadcrumbRefusals.len >= stack.len:
    vm.breadcrumbRefusals.setLen(stack.len - 1)
  if resolvedChain.isSome:
    vm.onCancelLoad()
    vm.setRefusal("")
    vm.activeChain.val = resolvedChain
    vm.rememberBreadcrumbChain(resolvedChain.get)
  else:
    vm.refuseSidePanel(cellOriginRefusalText(query))

proc recordRowChain(vm: OriginChainVM; expression, stop: string;
                    chain: OriginChain) =
  var chains = vm.rowChains.val
  chains[expression] = RowChain(stop: stop, chain: chain)
  vm.rowChains.val = chains

proc forgetRowRequest(vm: OriginChainVM; expression, stop: string) =
  ## A row's request that produced no chain may be asked again: re-expanding
  ## the row retries it.
  if vm.rowChainsAskedStop == stop:
    vm.rowChainsAsked.excl(expression)

proc rowChainAt*(vm: OriginChainVM; expression, stop: string): Option[OriginChain] =
  ## The chain of the State-pane row `expression` at `stop`, if one was
  ## answered there. Reactive: reads `rowChains`.
  let chains = vm.rowChains.val
  if chains.hasKey(expression) and chains[expression].stop == stop:
    some(chains[expression].chain)
  else:
    none(OriginChain)

proc loadRowChain*(vm: OriginChainVM; expression: string; location: Location) =
  ## Ask for the chain of the State-pane row `expression` at the current
  ## stop, for the in-row block (spec §3.2.1, "expands the row in place"):
  ## the answer lands in `rowChains` only, so the side panel's chain, its
  ## pending request and its breadcrumb trail are left alone. Asked at most
  ## once per row per stop, so the expand click and the re-ask after a move
  ## cannot duplicate it.
  if vm.store.isNil or vm.store.directBackend.isNil:
    return
  let stop = stopIdentityOf(vm.store.debugger.val)
  if vm.rowChainAt(expression, stop).isSome:
    return
  if vm.engineMissing:
    # Not counted as asked: expanding the row again asks once there is one.
    return
  if vm.rowChainsAskedStop != stop:
    vm.rowChainsAskedStop = stop
    vm.rowChainsAsked = initHashSet[string]()
  if expression in vm.rowChainsAsked:
    return
  vm.rowChainsAsked.incl(expression)
  vm.requestRowChain(expression)

# ---------------------------------------------------------------------------
# Continuing a cut-off chain (spec §5.3.1, "continue tracing")
# ---------------------------------------------------------------------------

const SidePanelContinuation* = "<side panel>"
  ## `continuationKey` of the side panel's chain (a key no variable name is).

proc continuationKey*(expression: string): string =
  ## `continuing`'s key for the State-pane row `expression`'s chain.
  expression

proc isContinuing*(vm: OriginChainVM; key: string): bool =
  ## Reactive: reads `continuing`.
  key in vm.continuing.val

proc appendChainPage*(shown, page: OriginChain): OriginChain =
  ## The chain the user sees after a continuation: `shown`'s hops, then the
  ## hops `page` (the continuation's answer) walked, ending where `page`
  ## ends — at the origin, or cut off again with `page`'s continuation.
  result = shown
  result.hops = shown.hops & page.hops
  result.terminator = page.terminator
  result.truncated = page.truncated
  result.continuationToken = page.continuationToken
  result.metrics = page.metrics
  result.crossProcessSpans = shown.crossProcessSpans & page.crossProcessSpans
  result.confidence = min(shown.confidence, page.confidence)

proc cannotContinue(shown: OriginChain; reason: string): OriginChain =
  ## `shown`, told that it cannot be continued and why: the engine refused
  ## its continuation (the replay no longer holds the point, the sources
  ## changed). The chain stays as walked; tracing the value again starts it
  ## over.
  result = shown
  result.continuationToken = none(string)
  result.terminator.expression =
    if reason.len > 0: "cannot continue: " & reason
    else: "cannot continue; trace the value again"

proc sendContinuation(vm: OriginChainVM; key: string; shown: OriginChain;
                      apply: proc(chain: OriginChain)) =
  ## Ask the engine to go on with `shown` from its continuation token and
  ## hand `apply` the chain with the new hops appended. It is not the side
  ## panel's question (`askPanelChain`): its answer is a page of a chain, not
  ## a whole one.
  if vm.store.isNil or vm.store.directBackend.isNil or not shown.canContinue:
    return
  if vm.isContinuing(key):
    return
  var keys = vm.continuing.val
  keys.incl(key)
  vm.continuing.val = keys
  let args = originChainArgs(
    expression = shown.queryVariable,
    stepId = shown.queryStepId,
    maxHops = vm.preferences.val.defaultMaxHops,
    continuationToken = shown.continuationToken,
  )
  let vmRef = vm
  let done = proc() =
    var keys = vmRef.continuing.val
    keys.excl(key)
    vmRef.continuing.val = keys
  async_compat.onComplete(vm.store.directBackend.send("ct/originChain", args),
    onSuccess = proc(response: JsonNode) =
      let body = responseBody(response)
      if responseSucceeded(response) and body.hasKey("hops"):
        apply(appendChainPage(shown, parseOriginChain(body)))
      else:
        apply(cannotContinue(shown, responseMessage(response)))
      done(),
    onError = proc(message: string) =
      apply(cannotContinue(shown, message))
      done())

proc continueRowChain*(vm: OriginChainVM; expression: string) =
  ## "Continue tracing" under the State-pane row `expression`: walk the
  ## row's cut-off chain further and show it longer in place. The chain is
  ## the one asked at the current stop; a row whose chain is another stop's
  ## has nothing to continue.
  if vm.store.isNil:
    return
  let stop = stopIdentityOf(vm.store.debugger.val)
  let shown = vm.rowChainAt(expression, stop)
  if shown.isNone:
    return
  let vmRef = vm
  vm.sendContinuation(continuationKey(expression), shown.get,
    proc(chain: OriginChain) =
      # Only while the row still shows the chain at that stop: after a move
      # the row asks afresh, and a late page must not land on it.
      if vmRef.rowChainAt(expression, stop).isSome:
        vmRef.recordRowChain(expression, stop, chain))

proc continueActiveChain*(vm: OriginChainVM) =
  ## "Continue tracing" in the side panel: walk its cut-off chain further.
  ## A mirror's (a VS Code panel) is the primary's to run.
  if vm.actionSink.forwards("originChain", "continueActiveChain", newJObject()):
    return
  let shown = vm.activeChain.val
  if shown.isNone:
    return
  let vmRef = vm
  let asked = shown.get
  vm.sendContinuation(SidePanelContinuation, asked,
    proc(chain: OriginChain) =
      # Only while the panel still shows the chain that was continued: a
      # chain asked for since replaced it.
      let now = vmRef.activeChain.val
      if now.isSome and now.get == asked:
        vmRef.activeChain.val = some(chain)
        vmRef.rememberBreadcrumbChain(chain))

proc isAsking*(vm: OriginChainVM): bool =
  ## Whether the side panel's question is being asked. Reactive. A VM
  ## assembled field by field may carry no `loading` signal: it asks nothing.
  not vm.loading.isNil and vm.loading.val

proc panelNotice*(vm: OriginChainVM): string =
  ## What the side panel says in place of a chain: why there is none, or
  ## that the question is being asked; "" when neither. Reactive: reads
  ## `refusal` and `loading`.
  let refusal = vm.refusalText()
  let asking = vm.isAsking()
  if refusal.len > 0: refusal
  elif asking: ChainAskingText
  else: ""

proc sidePanelShown*(vm: OriginChainVM): bool =
  ## Whether a host draws the side panel now: it is open and has something
  ## to show: a chain, the refusal that stands in for one, or that the
  ## question is being asked. Reactive: reads `sidePanelOpen`, `activeChain`,
  ## `refusal` and `loading`, so a host's render effect follows all four.
  let open = vm.sidePanelOpen.val
  let chain = vm.activeChain.val
  let notice = vm.panelNotice()
  open and (chain.isSome or notice.len > 0)

proc sidePanelShowsChain*(vm: OriginChainVM): bool =
  ## Whether the side panel is open on a chain, not on the words that stand
  ## in for one: when the code editor marks the chain's hops (spec §8.1).
  vm.sidePanelOpen.val and vm.activeChain.val.isSome

proc chainHopMarks*(vm: OriginChainVM): seq[OriginLocation] =
  ## The source lines a code editor marks: the hops of the chain the side
  ## panel shows, whichever way it came to show it (an answer, an earlier
  ## breadcrumb), and none while it shows no chain. Reactive.
  if vm.sidePanelShowsChain():
    for hop in vm.activeChain.val.get.hops:
      if hop.location.path.len > 0 and hop.location.line > 0:
        result.add hop.location

proc closeSidePanel*(vm: OriginChainVM) =
  ## Dismiss the side panel without clearing ``activeChain`` (so the
  ## same chain can be re-opened without re-fetching). Wired to the
  ## panel's Esc key handler per spec §13.0.
  vm.sidePanelOpen.val = false

proc rememberBreadcrumbChain(vm: OriginChainVM; chain: OriginChain) =
  ## The side panel's chain just arrived: it answers the latest breadcrumb.
  let depth = vm.breadcrumbStack.val.len
  if depth == 0:
    return
  vm.breadcrumbChains.setLen(depth)
  vm.breadcrumbChains[depth - 1] = some(chain)

proc dropPanelQuestion(vm: OriginChainVM) =
  ## The side panel asks the engine nothing now: an answer still out is not
  ## wanted any more and writes nothing.
  batch(proc() =
    vm.loading.val = false
    if not vm.panel.isNil:
      vm.panel.question.val = none(ChainQuestion))

proc applyChainResponse*(vm: OriginChainVM; chain: OriginChain) =
  ## Show `chain` in the side panel, in place of whatever question it was
  ## asking: a caller that has a chain of its own.
  batch(proc() =
    vm.dropPanelQuestion()
    vm.showPanelChain(chain))

proc answersPanelQuestion*(vm: OriginChainVM; chain: OriginChain): bool =
  ## Whether `chain`, from an event, is about the side panel's question. The
  ## event does not name its request: the variable is compared, and the step
  ## where both name one.
  if vm.panel.isNil or vm.panel.question.value.isNone:
    return false
  let question = vm.panel.question.value.get
  let otherStep = question.stepId >= 0 and chain.queryStepId >= 0 and
    chain.queryStepId != question.stepId
  chain.queryVariable == question.expression and not otherStep

proc applyLateChain*(vm: OriginChainVM; chain: OriginChain): bool =
  ## An answer that came after the transport had given its request up: shown,
  ## when it is about the question the side panel still says was not answered.
  ##
  ## The engine sends the same event for every chain, a State-pane row's too.
  ## At the stop the question was asked at, that is the same chain; at another
  ## stop it is not, and nor is the next page of a chain being continued.
  if vm.panel.isNil or vm.isDisposed or not vm.panel.timedOut or
      not vm.answersPanelQuestion(chain):
    return false
  let question = vm.panel.question.value.get
  let moved = question.stepId < 0 and
    stopIdentityOf(vm.store.debugger.value) != question.stop
  if moved or vm.continuing.value.len > 0:
    return false
  batch(proc() =
    vm.panel.timedOut = false
    vm.answerPanelQuestion(question, chain)
    vm.panel.question.val = none(ChainQuestion))
  true

proc listenForLateChain(vm: OriginChainVM) =
  ## Hear the engine's chain events, from the first question that timed out
  ## on: over the connection that carried it, which is a page's own where the
  ## session's is another (`directBackend`).
  let backend = vm.store.directBackend
  if vm.panel.listening or backend.isNil or backend.onEventProc.isNil:
    return
  vm.panel.listening = true
  let vmRef = vm
  backend.onEvent proc(event: JsonNode) =
    if event.isNil or event.kind != JObject or not vmRef.panel.timedOut:
      return
    if event{"kind"}.getStr notin [OriginEventName, "CtUpdatedOriginChain"]:
      return
    let body = if event.hasKey("data"): event["data"] else: event
    if body.kind == JObject and body.hasKey("hops"):
      discard vmRef.applyLateChain(parseOriginChain(body))

proc applyChainEvent*(vm: OriginChainVM; chain: OriginChain): bool =
  ## A chain that came in a `ct/updated-origin-chain` event, which the engine
  ## sends beside each answer: for a host that waits for the event (the
  ## terminal), whose answer's own continuation may run before or after it.
  ## `true` when it answers the side panel's question, whichever of the two
  ## came first; the later one then writes nothing.
  ##
  ## It is matched by what it is about (`answersPanelQuestion`), so the event
  ## of a question that was cancelled, replaced by one about another value, or
  ## refused, writes nothing and answers `false`.
  if not vm.answersPanelQuestion(chain):
    return false
  let question = vm.panel.question.value.get
  let asking = vm.loading.value
  if not asking and vm.activeChain.value.isNone:
    return false
  batch(proc() =
    if asking:
      vm.answerPanelQuestion(question, chain)
    vm.panel.question.val = none(ChainQuestion))
  true

proc onCancelLoad*(vm: OriginChainVM) =
  ## Stop asking the side panel's question: its answer, when it comes,
  ## writes nothing.
  vm.dropPanelQuestion()

proc onSeekToHop*(vm: OriginChainVM; hop: OriginHop) =
  ## Invoke the host-provided seek bridge (spec §3.3 "Click a hop").
  ## Falls back to a `ct/history-jump` payload via the backend
  ## directly when no host bridge is installed (e.g. in unit tests).
  if vm.actionSink.forwards("originChain", "seekToHop",
      %*{"stepId": hop.stepId, "rrTicks": hop.location.rrTicks}):
    return
  if not vm.onSeekProc.isNil:
    let loc = Location(file: hop.location.path, line: hop.location.line)
    vm.onSeekProc(hop.stepId, loc)
    return
  if vm.store.isNil or vm.store.directBackend.isNil:
    return
  # Fallback: forward the seek as a history-jump request so the
  # existing backend dispatcher (`ct/history-jump`) handles it.
  #
  # A FLAT `Location`, because that is what the command deserialises into.
  # This used to send `{expression, location: {path, line, rrTicks}, stepId}`
  # — a shape invented here, whose only field name in common with the
  # backend's `task::Location` is `expression`, which decides nothing.  The
  # destination fields sat one level down under `location` and so were never
  # read.  `Location` is `#[serde(default)]` at container level, so the
  # backend did not reject the payload: it deserialised a fully zeroed
  # location and seeked to `rrTicks = 0`, landing every hop click on the
  # first step of the recording and answering `success` (codetracer#698).
  #
  # `rrTicks` is the field `db.rs`'s `location_jump` actually navigates by,
  # and the backend now REFUSES a jump payload that omits it, so this shape
  # cannot silently regress to the nested one.
  let args = %*{
    "path": hop.location.path,
    "line": hop.location.line,
    "rrTicks": hop.location.rrTicks,
    "highLevelPath": hop.location.path,
    "highLevelLine": hop.location.line,
    "expression": hop.targetExpr,
  }
  vm.store.requestHistoricalNavigation("ct/history-jump", args)

proc onSwitchToSpan*(vm: OriginChainVM; span: CrossProcessSpan) =
  ## M29 §14.8 — switch the active recording to the one owning
  ## `span` and seek the editor to the span's first hop in the
  ## chain. Fires the `onSwitchProcessProc` bridge so the renderer
  ## routes through `SessionViewModel.onSwitchProcess`; then
  ## dispatches a seek via `onSeekProc` to the span's first hop so
  ## the editor follows. Both bridges are optional — unit tests can
  ## install one without the other and the call is a no-op for
  ## unconfigured surfaces.
  if not vm.onSwitchProcessProc.isNil and span.recordingId.len > 0:
    vm.onSwitchProcessProc(span.recordingId)
  let chainOpt = vm.activeChain.val
  if chainOpt.isNone:
    return
  let chain = chainOpt.get
  let idx = int(span.firstHopIndex)
  if idx < 0 or idx >= chain.hops.len:
    return
  vm.onSeekToHop(chain.hops[idx])

proc onPinChain*(vm: OriginChainVM; chain: OriginChain) =
  ## Pin `chain` in both the VM's local list and the scratchpad
  ## component (via `onPinChainProc`).
  var pinned = vm.pinnedChains.val
  pinned.add(chain)
  vm.pinnedChains.val = pinned
  if not vm.onPinChainProc.isNil:
    vm.onPinChainProc(chain)

proc onPushBreadcrumb*(vm: OriginChainVM; entry: BreadcrumbEntry) =
  ## Manually push a breadcrumb (used by the side-panel's recursive
  ## "Show value origin on operand" navigation).
  var stack = vm.breadcrumbStack.val
  stack.add(entry)
  vm.breadcrumbStack.val = stack
  if vm.breadcrumbStops.len >= stack.len:
    vm.breadcrumbStops.setLen(stack.len - 1)

proc onPopBreadcrumb*(vm: OriginChainVM): Option[BreadcrumbEntry] =
  ## Pop the most-recent breadcrumb entry. Returns the popped entry
  ## (or `none` when the stack was empty) so the host can re-issue
  ## the matching `ct/originChain` if needed.
  var stack = vm.breadcrumbStack.val
  if stack.len == 0:
    return none(BreadcrumbEntry)
  let last = stack[^1]
  stack.setLen(stack.len - 1)
  vm.breadcrumbStack.val = stack
  if vm.breadcrumbChains.len > stack.len:
    vm.breadcrumbChains.setLen(stack.len)
  if vm.breadcrumbRefusals.len > stack.len:
    vm.breadcrumbRefusals.setLen(stack.len)
  if vm.breadcrumbStops.len > stack.len:
    vm.breadcrumbStops.setLen(stack.len)
  some(last)

proc onClearBreadcrumbs*(vm: OriginChainVM) =
  ## Clear the entire breadcrumb stack (called on session switch).
  vm.breadcrumbStack.val = @[]
  vm.breadcrumbChains.setLen(0)
  vm.breadcrumbRefusals.setLen(0)
  vm.breadcrumbStops.setLen(0)

proc onSelectBreadcrumb*(vm: OriginChainVM; index: int) =
  ## A press on the breadcrumb at `index` (spec §3.3: the breadcrumbs list
  ## the queries "the user navigated through, allowing easy back-up"): the
  ## queries after it are popped, and the side panel shows its chain again.
  ##
  ## The chain shown is the one that breadcrumb was answered with, not a new
  ## query: a breadcrumb asked at the current stop (`stepId` -1) asked again
  ## after a move would answer about a different moment. A breadcrumb that
  ## holds no chain, because no answer arrived or the engine refused, is asked
  ## again. One that was answered keeps that chain when it is asked again and
  ## refused. A
  ## question still asked is dropped, so its late answer cannot replace the
  ## chain gone back to. A mirror (a VS Code panel) holds no answers and has
  ## no connection to ask over: the primary goes back.
  if vm.actionSink.forwards("originChain", "selectBreadcrumb",
      %*{"index": index}):
    return
  let stack = vm.breadcrumbStack.val
  if index < 0 or index >= stack.len:
    return
  var kept = stack
  kept.setLen(index + 1)
  vm.breadcrumbStack.val = kept
  if vm.breadcrumbChains.len > index + 1:
    vm.breadcrumbChains.setLen(index + 1)
  if vm.breadcrumbRefusals.len > index + 1:
    vm.breadcrumbRefusals.setLen(index + 1)
  if vm.breadcrumbStops.len > index + 1:
    vm.breadcrumbStops.setLen(index + 1)
  vm.onCancelLoad()
  vm.sidePanelOpen.val = true
  if index < vm.breadcrumbRefusals.len and
      vm.breadcrumbRefusals[index].len > 0:
    # A refused question (a pixel's) is refused again, not asked as a
    # variable.
    vm.refuseSidePanel(vm.breadcrumbRefusals[index])
    return
  vm.setRefusal("")
  if index < vm.breadcrumbChains.len and vm.breadcrumbChains[index].isSome:
    vm.activeChain.val = vm.breadcrumbChains[index]
  else:
    if stack[index].stepId < 0:
      # Asked about the stop the debugger is at now: that is the question the
      # breadcrumb stands for from here on (#1031).
      vm.breadcrumbStops.setLen(index + 1)
      vm.breadcrumbStops[index] = stopIdentityOf(vm.store.debugger.val)
    vm.askPanelChain(stack[index].variableName, stack[index].stepId)

proc toggleExpanded*(vm: OriginChainVM; row: VariableId) =
  ## Toggle the inline expansion state for `row`. The State Pane
  ## subscribes to `expandedOrigins` and renders the in-row chain
  ## when the row's id is in the set.
  var expanded = vm.expandedOrigins.val
  if row in expanded:
    expanded.excl(row)
  else:
    expanded.incl(row)
  vm.expandedOrigins.val = expanded

proc isExpanded*(vm: OriginChainVM; row: VariableId): bool =
  row in vm.expandedOrigins.val

proc enqueuePlaceholderFill*(vm: OriginChainVM; token: string) =
  ## Queue `token` for the next batched `ct/originSummary` request
  ## (spec §3.2.3 batch fill). Duplicate tokens are de-duped before
  ## the request fires so a scroll event that touches the same
  ## placeholder twice does not cost two round-trips.
  if token.len == 0:
    return
  var queue = vm.placeholderFillQueue.val
  if token notin queue:
    queue.add(token)
    vm.placeholderFillQueue.val = queue

proc flushPlaceholderFill*(vm: OriginChainVM) =
  ## Dispatch the queued `ct/originSummary` batch immediately. Does
  ## nothing when the queue is empty, or while another batch is read: the
  ## tokens stay queued, and the next batch takes them (`summaryFill`).
  let queue = vm.placeholderFillQueue.val
  if queue.len == 0 or vm.summaryFill.isNil:
    return
  if vm.store.isNil or vm.store.directBackend.isNil:
    return
  discard vm.summaryFill.call(queue)

proc applySummaryResponse*(vm: OriginChainVM; tokens: openArray[string];
                           summaries: openArray[OriginSummary]) =
  ## Apply a decoded `ct/originSummary` response. Populates
  ## `lastResolvedSummaries` so `[?]` pills know to upgrade
  ## themselves, and drains the resolved tokens from
  ## `placeholderFillQueue`.
  var cache = vm.lastResolvedSummaries.val
  let n = min(tokens.len, summaries.len)
  for i in 0 ..< n:
    cache[tokens[i]] = summaries[i]
  vm.lastResolvedSummaries.val = cache

  var queue = vm.placeholderFillQueue.val
  queue = queue.filterIt(it notin tokens)
  vm.placeholderFillQueue.val = queue

proc summaryBatchSettled(vm: OriginChainVM; asked: seq[string];
                         outcome: Outcome[JsonNode]) =
  ## Apply a batch's answer, and go on with whatever was queued while it was
  ## read. Tokens the engine refused stay queued and go with the next token
  ## that asks: sent again at once, they would be refused without end.
  if outcome.kind == OutcomeKind.answered and responseSucceeded(outcome.value):
    vm.applySummaryResponse(asked,
      parseOriginSummariesResponse(responseBody(outcome.value)))
  if outcome.kind in {OutcomeKind.answered, OutcomeKind.failed} and
      vm.placeholderFillQueue.val.anyIt(it notin asked):
    vm.flushPlaceholderFill()

proc setShowContainingFunction*(vm: OriginChainVM; inline: bool) =
  ## Update the inline-badge `showContainingFunction` preference
  ## (spec §3.7). The side-panel toggle is updated via the dedicated
  ## `setShowContainingFunctionPanel` helper below.
  vm.derivePreferences("originBadge.showContainingFunction") do (
      p: var OriginPreferences):
    p.showContainingFunctionInline = inline

proc setShowContainingFunctionPanel*(vm: OriginChainVM; show: bool) =
  vm.derivePreferences("originBadge.showContainingFunction.sidePanel") do (
      p: var OriginPreferences):
    p.showContainingFunctionPanel = show

proc setExpressionStyle*(vm: OriginChainVM; style: OriginExpressionStyle) =
  ## Update `originBadge.expressionStyle` (spec §3.7).
  vm.derivePreferences("originBadge.expressionStyle") do (
      p: var OriginPreferences):
    p.expressionStyle = style

proc setEagerMode*(vm: OriginChainVM; surface: OriginPaneSurface;
                   mode: OriginEagerMode) =
  ## Override the per-surface eager/placeholder default (spec §3.2.3
  ## V1 defaults table + §3.7 `originDisplay.eagerMode.<surface>`).
  vm.derivePreferences("originDisplay.eagerMode") do (
      p: var OriginPreferences):
    p.eagerMode[surface] = mode

proc setBatchFillVisible*(vm: OriginChainVM; on: bool) =
  vm.derivePreferences("originDisplay.batchFillVisible") do (
      p: var OriginPreferences):
    p.batchFillVisible = on

proc setBatchFillThrottleMs*(vm: OriginChainVM; ms: int) =
  vm.derivePreferences("originDisplay.batchFillThrottleMs") do (
      p: var OriginPreferences):
    p.batchFillThrottleMs = ms

proc setDefaultMaxHops*(vm: OriginChainVM; maxHops: int) =
  vm.derivePreferences("originChain.defaultMaxHops") do (
      p: var OriginPreferences):
    p.defaultMaxHops = maxHops

proc setCollapseTrivialChainsThreshold*(vm: OriginChainVM; threshold: int) =
  vm.derivePreferences("originChain.collapseTrivialChainsThreshold") do (
      p: var OriginPreferences):
    p.collapseTrivialChainsThreshold = threshold

# ---------------------------------------------------------------------------
# Convenience derived helpers callable from the view layer
# ---------------------------------------------------------------------------

proc badgeText*(vm: OriginChainVM; summary: OriginSummary;
                atSidePanel: bool = false): string =
  badgeTextForSummary(summary, vm.preferences.val, atSidePanel)

proc currentEagerMode*(vm: OriginChainVM;
                      surface: OriginPaneSurface): OriginEagerMode =
  let prefs = vm.preferences.val
  if prefs.eagerMode.hasKey(surface):
    prefs.eagerMode[surface]
  else:
    oemEager

# ---------------------------------------------------------------------------
# Factory
# ---------------------------------------------------------------------------

proc createOriginChainVM*(store: ReplayDataStore): OriginChainVM =
  ## Create an OriginChainVM inside a reactive root owned by
  ## `withViewModel`. The reactive root is disposed via `vm.dispose()`.
  ##
  ## Mirrors the construction pattern used by `flow_vm.nim` /
  ## `event_log_vm.nim`. No auto-load effect — `OriginChainVM` is
  ## driven entirely by user actions (badge click / context menu /
  ## command palette / keyboard shortcut), so registering a
  ## debugger-position effect would issue spurious requests on every
  ## move.
  withViewModel proc(dispose: proc()): OriginChainVM =
    let vm = OriginChainVM(
      store: store,
      activeChain: createSignal(none(OriginChain)),
      refusal: createSignal(""),
      loading: createSignal(false),
      pinnedChains: createSignal(newSeq[OriginChain]()),
      expandedOrigins: createSignal(initHashSet[VariableId]()),
      breadcrumbStack: createSignal(newSeq[BreadcrumbEntry]()),
      preferences: createSignal(defaultOriginPreferences()),
      placeholderFillQueue: createSignal(newSeq[string]()),
      lastResolvedSummaries: createSignal(
        initTable[string, OriginSummary]()),
      sidePanelOpen: createSignal(false),
      continuing: createSignal(initHashSet[string]()),
      rowChains: createSignal(initTable[string, RowChain]()),
      panel: PanelChain(question: createSignal(none(ChainQuestion))),
      disposeProc: dispose,
    )
    vm.panel.answer = createAsync(
      proc(): Option[ChainQuestion] = vm.panel.question.val,
      proc(asked: Option[ChainQuestion]): PlatformFuture[JsonNode] =
        let question = asked.get
        vm.store.directBackend.send("ct/originChain", originChainArgs(
          expression = question.expression,
          stepId = question.stepId,
          maxHops = question.maxHops)),
      onSettled = proc(asked: Option[ChainQuestion];
                       outcome: Outcome[JsonNode]) =
        vm.panelQuestionSettled(asked.get, outcome))
    vm.summaryFill = createAction(
      proc(tokens: seq[string]): PlatformFuture[JsonNode] =
        vm.store.directBackend.send("ct/originSummary",
                                    originSummaryArgs(tokens)),
      whenBusy = WhenBusy.refuse,
      onSettled = proc(tokens: seq[string]; outcome: Outcome[JsonNode]) =
        vm.summaryBatchSettled(tokens, outcome))
    vm.inFlightSummary = createMemo[bool] proc(): bool =
      vm.summaryFill.inFlight
    vm

# Re-export `encodeLocation` so callers (`state.nim`, `value.nim`) can
# build location arguments without duplicating the JSON shape.
proc locationToJson*(loc: Location): JsonNode = encodeLocation(loc)
