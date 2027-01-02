## viewmodels/flow_vm.nim
##
## FlowVM — ViewModel for the Flow panel.
##
## Holds reactive state for:
## - Flow mode (call, line, function)
## - Selected iteration and hovered step
## - Whether to show raw values
##
## Derives:
## - `isLoading`: whether a flow data request is in flight
## - `totalIterations`: total number of iterations available
##
## Holds the flow window of the stop — decoded once (`flowLayoutWindowOf`),
## for every view, and read by every surface that draws flow: the desktop's
## inline flow in Monaco, the terminal's and GPUI's overlays, the flow pane,
## the VS Code host (Shared-DOM-Front-Ends D7.4 (b)). The window is asked for
## once per stop by the session's stop loader (`sdk/stop_loader`, pane
## `spFlow`, through `requestWindow`) **and the answer is consumed**: the
## loop shape of the returned window and the trace tick the window was
## computed for are stored, and the selected iteration is re-derived from
## them. The engine answers on the `ct/updated-flow` event; the `ct/load-flow`
## reply that follows it is an acknowledgement naming that event
## (`isFlowAcknowledgement`, CodeTracer-DAP-Extensions.md, `ct/load-flow`), so
## a request is settled by whichever of the two delivers the window — never
## by both. The event does not say which request it answers, so this ViewModel
## keeps its requests in the order it sent them (`FlowRequests`), and only the
## newest one's answer reaches the panel.
##
## That last part is the whole point (#593/#595). The Omniscience loop
## counter is not a free-standing widget: it must show which iteration the
## debugger is *currently inside*, and the debugger's position and the loop
## window arrive together, in this answer. A ViewModel that fires
## `ct/load-flow` and ignores the reply cannot express the bug at all —
## which is exactly how the previous "loop iteration display" tests here
## passed while the panel was broken: they wrote `iterationCount`
## themselves and asserted a setter.
##
## Usage:
##   let vm = createFlowVM(store)
##   echo vm.flowMode.val          # fmCall
##   vm.setMode(fmLine)
##   vm.requestWindow()            # what the stop loader does at each stop
##   echo vm.totalIterations.val   # derived from the loaded flow window

import std/[algorithm, json, options, strutils, tables]
import ./action_sink

import isonim/core/[signals, computation, owner, async_compat, batch]
import isonim/viewmodel

import ../backend/backend_service
import ../json_ints
import ../store/[replay_data_store, types]

# The iteration arithmetic is shared verbatim with the legacy Karax loop
# control in `ui/flow.nim`, so that both surfaces can never disagree about
# which iteration a tick belongs to. `flow_loop_math` imports nothing and
# compiles on both backends; see its header.
import ../../ui/flow_loop_math
import ./flow_layout
import ./flow_value_text
import ./flow_condition_highlight
export flow_value_text, flow_condition_highlight
# PLAT-42 — the per-line flow decision. `flowStyledLines` is the body of the
# desktop editor's `flowStyleLines`; calling it here rather than re-deriving
# "which lines ran" is what keeps every medium on ONE rule
# (Verification-Harness-Traps §30). It is imported from `common/` rather than
# from `ui/flow_line_styles` (which re-exports it with the CSS classes) so the
# Embed SDK facade reaches no module of the desktop UI tree.
import ../../../common/flow_line_rule
export flow_line_rule.FlowStyledLine, flow_line_rule.FlowLineStyleKind

# The `ct/load-flow` wire vocabulary, shared with the engine. A leaf module
# with no imports, exactly so both this layer and `common_types` can hold the
# same strings; see its header for why the wire form is a name.
import ../../../common/flow_mode_wire
# The step values arrive with their default-valued fields elided.
import ../../../common/flow_wire
# PLAT-2's value pipeline, for the flow pane's values (`presentFlowValue`).
import ../../../common/value_presentation
import ../../../common/value_presentation/json_adapter
export flow_mode_wire

type
  FlowMode* = enum
    ## The three flow visualisation modes.
    ##
    ## This is a **view granularity**, local to the panel. It is NOT the
    ## engine's `ct/load-flow` flow mode, which has two values (`call`,
    ## `diff`) and selects a different *query*. `engineFlowModeWireName`
    ## below is the only place the two meet.
    fmCall      ## Show flow at the call level
    fmLine      ## Show flow at the line level
    fmFunction  ## Show flow at the function level

  FlowStepEntry* = object
    step*: int
    location*: string
    line*: int
      ## The source line of `location` (0 when unknown).
    expression*: string
    beforeValue*: string
    afterValue*: string
      ## The texts, when the row was built with them (a host's own rows, a
      ## test). A row decoded from a window leaves them empty and carries
      ## the window's values in `before` / `after` instead, presented when
      ## first read (`beforeText`, `afterText`) or with their band
      ## (`FlowVM.presentBand`; Omniscience-Flow.md "A flow value is
      ## presented when it is drawn").
    before*: FlowValueText
    after*: FlowValueText
    beforeRecorded*: PValue
    afterRecorded*: PValue
      ## The recorded values behind `beforeValue` / `afterValue` (nil when
      ## none was recorded, or when the row carries `before` / `after`:
      ## `beforeRecordedOf` builds it from them on demand): what a surface
      ## renders again through a presenter set of its own — the editor's
      ## inline values through the running plugins' visualisers — and what it
      ## asks a computed visualiser about.
    loop*: int
      ## The loop the step ran in (the backend's `FlowStep.loop`; 0: none).
    iteration*: int
      ## Its iteration of that loop.

  FlowStepEvent* = object
    ## An event a step recorded (`FlowStep.events`): output the program
    ## wrote, an error — what the desktop's flow draws as a `<stdout>` chip
    ## before the step's values (`ui/flow.nim`'s `flowEventValue`).
    step*: int
    location*: string
    name*: string
      ## The chip's name, `flowEventValue`'s: `stdout`, `stderr`, `stdin`,
      ## `error`, or the EVM event's metadata.
    text*: string
    loop*: int
    iteration*: int

  FlowLoopInfo* = object
    ## One loop of the loaded flow window, as the backend describes it in
    ## `FlowViewUpdate.loops` (`src/db-backend/src/task.rs`).
    ##
    ## Only the fields the loop control needs are kept. `rrTicksForIterations`
    ## holds the trace tick of each iteration's loop HEADER, so it is a list of
    ## interval starts, not of positions the debugger stops on — see
    ## `flow_loop_math.activeIterationForTicks`.
    first*: int              ## First source line of the loop (its header).
    last*: int               ## Last source line of the loop body.
    registeredLine*: int     ## Line the loop control is attached to.
    rrTicksForIterations*: seq[Tick]

  FlowWindowReturn* = object
    ## A value a step of the window returned (its `return` expression), with
    ## the pass it belongs to — what an editor overlay draws at the line.
    line*: int
    loop*: int
      ## The step's loop; 0 when it ran outside every real loop, in which case
      ## it belongs to no pass and is shown whatever pass is selected.
    iteration*: int
    text*: string

  FlowRequest = ref object
    ## One `ct/load-flow` sent and not yet done with. It is told its outcome
    ## once (`onDone`): when its event arrives, or its reply says that there
    ## is none.
    onDone: proc(applied: bool) {.closure.}
    replaced: bool
      ## A newer request of the same query was sent since: the panel shows
      ## that one's state, and this one's answer writes nothing.
    acknowledged: bool
      ## Its reply was the acknowledgement; its event is still to come.
    answered: bool
      ## An event was taken for its answer (or the reply carried the window).
    told: bool
      ## `onDone` has been told.
    held: JsonNode
      ## The event taken for the answer of a replaced request, until the
      ## reply confirms it: a refused request has no event, so the event was
      ## then a later request's (`passOn`).
    timedOut: bool
      ## Nothing answered it in time, but the engine may still: it stays in
      ## the list so that its late event is not taken for a later request's.

  FlowRequests = ref object
    ## The requests of one query (`call` or `diff`), in the order sent. The
    ## engine serves its flow requests one at a time and in order, sends a
    ## `ct/updated-flow` ahead of the acknowledgement, and sends none for a
    ## request it refuses. The event names no request, and its location is
    ## the entry of the call rather than the position asked for, so the order
    ## is all that says which request an event answers.
    list: seq[FlowRequest]

  FlowVM* = ref object of ViewModel
    ## Reactive state for the Flow panel.
    ##
    ## Mutable signals:
    ##   flowMode          — which flow mode is active
    ##   selectedIteration — index of the selected iteration
    ##   hoveredStep       — index of the step currently under the cursor
    ##   showRawValues     — whether to display raw (unformatted) values
    ##
    ## Derived memos:
    ##   isLoading         — whether a flow data request is in flight
    ##   totalIterations   — total number of iterations from the backend
    ##
    ## The store reference is kept for the window request (`requestWindow`,
    ## at the debugger's position) and for navigation actions (click-step
    ## jump).
    actionSink*: ActionSink
      ## Set in a mirror session: user actions go to the primary
      ## (`action_sink`); nil on a primary.
    store*: ReplayDataStore

    # -- Mutable state --
    flowMode*: Signal[FlowMode]
    selectedIteration*: Signal[int]
    hoveredStep*: Signal[Option[int]]
    showRawValues*: Signal[bool]

    # -- Internal state for flow data --
    # These are owned by the VM since ReplayDataStore does not yet
    # have a dedicated flow sub-store.
    iterationCount*: Signal[int]
    loadingState*: Signal[LoadingState]
    steps*: Signal[seq[FlowStepEntry]]
    events*: Signal[seq[FlowStepEvent]]
      ## The window's steps' events, in step order.

    # -- Loaded flow window (written by `applyFlowUpdate`) --
    loops*: Signal[seq[FlowLoopInfo]]
      ## Loops of the current window, index-aligned with the backend's
      ## `FlowViewUpdate.loops`. Entry 0 is the backend's placeholder
      ## `Loop::default()` and is never a real loop.
    focusedLoop*: Signal[int]
      ## Index into `loops` of the loop whose control is on screen, or -1
      ## when the window contains no loop.
    windowRRTicks*: Signal[int]
    layoutWindow*: Signal[FlowLayoutWindow]
      ## The window as the inline-value layout reads it (`flow_layout`): every
      ## step with its expressions' values, and every loop with its passes.
      ## `sourceLines` is left empty — the source belongs to the consumer.
      ## Decoded here once, so a consumer that draws its own overlay (a web
      ## page, BlockTracer) does not keep a second decoder of the wire
      ## (Shared-DOM-Front-Ends D8).
    layoutWindows*: Signal[seq[FlowLayoutWindow]]
      ## The same, for every view of the window, index-aligned with the
      ## wire's `viewUpdates` (`EditorView`'s ordinals: the source, the
      ## target source, the instructions …). `layoutWindow` is entry 0. An
      ## editor showing another view of the code reads its own entry.
    windowReturns*: Signal[seq[FlowWindowReturn]]
    windowPath*: Signal[string]
      ## The file the window is on, as the engine names it.
    windowFunction*: Signal[string]
      ## The function the window is on.
    appliedWindows*: int
      ## How many windows `applyFlowUpdate` has adopted. Not a signal: nothing
      ## renders it. A host that waits for a window it asked for reads it
      ## before and after (`HeadlessDebugSession.loadFlow`).
    lastCallFlowTimedOut*: bool
      ## Whether the call-flow request that last reported its outcome got no
      ## answer at all within the transport's timeout (`{"timedOut": true}`,
      ## the desktop's `dap_backend`), rather than a refusal. The engine may
      ## still be walking it and deliver the window on the event later, so the
      ## stop loader does not retry it at the same stop
      ## (`StopLoader.loadStop`), which reads this in the request's `onDone`.
    callRequests: FlowRequests
      ## The `call` queries sent (`requestWindow`).
    diffRequests: FlowRequests
      ## The `diff` queries sent (`requestDiffFlow`).
    styledLines*: Signal[seq[FlowStyledLine]]
      ## PLAT-42 — what the flow can say about each SOURCE line of the window:
      ## `flskHit` (the line ran in this window) or `flskSkip` (it lies inside
      ## a branch arm that was not taken). Lines with no claim are absent.
      ##
      ## This is the per-line fact `PLAT22-PG2` said the ViewModel did not
      ## have. It was on the wire all along — `branchesTaken`, the function
      ## extent and `relevantStepCount` — and `applyFlowUpdate` discarded it,
      ## keeping only the loops.
      ## The debugger tick the current window was loaded for. This is the
      ## input the active iteration is derived from.

    # -- The trace diff's flow (a `--diff` session) --
    diffSession*: Signal[bool]
      ## The session was started with a diff (`ct run --diff`): the flow of
      ## the changed lines is loaded once, beside the call flow
      ## (the stop loader's `spDiffFlow`).
    diffLoadingState*: Signal[LoadingState]
    diffStyledLines*: Signal[seq[FlowStyledLine]]
      ## The diff flow's per-line facts, across the recording's changed lines
      ## — never the call window's (`styledLines`).
    diffSteps*: Signal[seq[FlowStepEntry]]
      ## The diff flow's steps.

    # -- Derived state --
    isLoading*: Memo[bool]
    totalIterations*: Memo[int]

# ---------------------------------------------------------------------------
# The engine boundary
# ---------------------------------------------------------------------------

const
  UpdatedFlowCommandName* = "ct/updated-flow"
    ## The DAP event name the engine emits (`src/db-backend/src/dap.rs`).
  UpdatedFlowEventKind* = "CtUpdatedFlow"
    ## The same event as the legacy renderer's event-bus spells it, which is
    ## what `RealBackendService` puts in `kind`. Both are accepted because
    ## which one arrives depends on whether the backend-manager is in the
    ## path, and a panel that recognised only one would be silently empty
    ## against the other.

proc engineFlowModeWireName*(mode: FlowMode): string =
  ## Translate this panel's view granularity into the engine's `ct/load-flow`
  ## flow mode.
  ##
  ## The two vocabularies are genuinely different and always were: the panel
  ## has three rendering granularities, the engine has two query modes
  ## (`call`, `diff`). What made that a defect rather than a design was
  ## sending `$mode` — `"fmCall"` — at a field the engine reads as a mode
  ## selector. It rejected the string outright; had the wire form been the
  ## ordinal the two enums *looked* like they shared, `fmLine` would have
  ## arrived as `diff` and silently answered a different question.
  ##
  ## All three view granularities are call flow as far as the engine is
  ## concerned — they differ in how the returned steps are laid out, which
  ## is a rendering decision this panel makes locally. `diff` has no view
  ## granularity behind it: it is a separate query (the stop loader's
  ## `spDiffFlow`), whose answer is held apart from the call window.
  ##
  ## The `case` is exhaustive on purpose: a fourth `fm*` member will not
  ## compile until someone decides what it means to the engine, which is the
  ## whole point of routing the translation through one named proc.
  case mode
  of fmCall, fmLine, fmFunction:
    FlowModeWireCall

proc isDiffFlowUpdate*(update: JsonNode): bool =
  ## Whether a `ct/updated-flow` payload answers the `diff` query. The engine
  ## names the query it answered (`FlowUpdate.mode`); an update without the
  ## field is a call flow, which is all an engine that predates it served on
  ## that path.
  not update.isNil and update.kind == JObject and
    update{"mode"}.getStr(FlowModeWireCall) == FlowModeWireDiff

proc isFlowAcknowledgement*(response: JsonNode): bool =
  ## Whether a `ct/load-flow` reply, as any transport resolves it, is the
  ## engine's acknowledgement: success, with a body naming the event that
  ## carries the answer (`{"event": "ct/updated-flow"}`,
  ## CodeTracer-DAP-Extensions.md, `ct/load-flow`). It is not an empty body
  ## because the desktop's body-only transport (`dap.asyncSendCtRequest`)
  ## resolves a refused or timed-out request with an empty body, and a
  ## request that waited for an event after one would wait for ever.
  responseSucceeded(response) and
    responseBody(response){"event"}.getStr("") == UpdatedFlowCommandName

# ---------------------------------------------------------------------------
# Actions
# ---------------------------------------------------------------------------

proc setMode*(vm: FlowVM; mode: FlowMode) =
  ## Switch to a different flow mode. The stop loader asks for the window
  ## again, because its `spFlow` key includes the flow mode.
  if vm.actionSink.forwards("flow", "setMode",
      %*{"mode": sinkArg(mode)}):
    return
  vm.flowMode.val = mode

proc maxIteration*(vm: FlowVM): int =
  ## Highest selectable iteration index, or -1 when no loop is loaded.
  ##
  ## Single definition on purpose: the counter's total, the arrows' clamp and
  ## their end-stop state must all agree. `ui/flow.nim` has the matching
  ## `maxLoopIteration`.
  vm.totalIterations.val - 1

proc loopIterationJumpArgs*(window: FlowLayoutWindow;
                            loopIndex, iteration: int;
                            currentRRTicks: int;
                            activeIteration: int;
                            fallbackPath: string = ""): Option[JsonNode] =
  ## Pure computation of the `ct/local-step-jump` DAP payload that moves the
  ## debugger cursor to the beginning of the selected loop iteration's block
  ## (first statement inside `(loop.first .. loop.last]`, falling back to
  ## `loop.first` only when the pass recorded no body statement).
  ##
  ## Moving the debugger cursor to the start of the iteration's block ensures
  ## that subsequent step operations AND click-to-enter-function interactions
  ## (`ct/source-call-jump`) naturally execute in that exact iteration.
  if loopIndex <= 0 or loopIndex >= window.loops.len:
    return none(JsonNode)
  let loop = window.loops[loopIndex]
  let total = loop.rrTicksForIterations.len
  if total <= 0:
    return none(JsonNode)
  let clamped = clamp(iteration, 0, total - 1)
  let path =
    if window.path.len > 0: window.path
    elif window.highLevelPath.len > 0: window.highLevelPath
    else: fallbackPath
  let targetIdx = firstBodyStepForIteration(window, loopIndex, clamped)
  if targetIdx != NoStep and targetIdx >= 0 and targetIdx < window.steps.len:
    let step = window.steps[targetIdx]
    if step.rrTicks >= 0:
      let reverse = currentRRTicks > 0 and step.rrTicks < currentRRTicks
      return some(%*{
        "path": path,
        "line": step.line,
        "stepCount": step.stepCount,
        "targetIteration": clamped,
        "firstLoopLine": loop.first,
        "rrTicks": step.rrTicks,
        "reverse": reverse,
        "activeIteration": activeIteration,
      })
  # Fallback when `iterationSteps` was not populated for this pass: jump to
  # the recorded header tick of that iteration.
  let headerTicks = loop.rrTicksForIterations[clamped]
  if headerTicks > 0:
    let reverse = currentRRTicks > 0 and headerTicks < currentRRTicks
    return some(%*{
      "path": path,
      "line": loop.first,
      "stepCount": 0,
      "targetIteration": clamped,
      "firstLoopLine": loop.first,
      "rrTicks": headerTicks,
      "reverse": reverse,
      "activeIteration": activeIteration,
    })
  none(JsonNode)

proc selectLoopIteration*(vm: FlowVM; loopIndex, iteration: int): bool =
  ## Select iteration `iteration` of `loopIndex` and move the debugger cursor
  ## to the beginning of that iteration's block via `ct/local-step-jump`.
  ##
  ## Returns `true` when a `ct/local-step-jump` command was dispatched to the
  ## backend. Updates `focusedLoop`, `iterationCount`, and `selectedIteration`
  ## immediately so rapid clicks never compute from a stale iteration (#595).
  if vm.actionSink.forwards("flow", "selectLoopIteration",
      %*{"loopIndex": loopIndex, "iteration": iteration}):
    return false
  let window = vm.layoutWindow.val
  if loopIndex <= 0 or loopIndex >= window.loops.len:
    return false
  let loop = window.loops[loopIndex]
  let total = loop.rrTicksForIterations.len
  if total <= 0:
    return false
  let clamped = clamp(iteration, 0, total - 1)
  let curTicks = int(vm.store.debugger.val.rrTicks)
  let prevIter =
    if vm.focusedLoop.val == loopIndex: vm.selectedIteration.val
    elif curTicks > 0: activeIterationForTicks(loop.rrTicksForIterations, curTicks)
    else: max(0, loop.iteration)
  vm.focusedLoop.val = loopIndex
  vm.iterationCount.val = total
  vm.selectedIteration.val = clamped
  let fallbackPath =
    if vm.windowPath.val.len > 0: vm.windowPath.val
    else: vm.store.debugger.val.location.file
  let jumpArgs = loopIterationJumpArgs(
    window, loopIndex, clamped, curTicks, prevIter, fallbackPath = fallbackPath)
  if jumpArgs.isSome and not vm.store.backend.isNil:
    discard vm.store.backend.send("ct/local-step-jump", jumpArgs.get())
    return true
  false

proc selectIteration*(vm: FlowVM; iteration: int) =
  ## Set the currently selected iteration index for the focused loop and move
  ## the debugger cursor to the beginning of that iteration's block when a flow
  ## window with loops is loaded. Clamped to [0, totalIterations - 1].
  if vm.actionSink.forwards("flow", "selectIteration",
      %*{"iteration": iteration}):
    return
  let focused = vm.focusedLoop.val
  let window = vm.layoutWindow.val
  if focused > 0 and focused < window.loops.len and
     window.loops[focused].rrTicksForIterations.len > 0:
    discard vm.selectLoopIteration(focused, iteration)
    return
  let maxIter = vm.maxIteration()
  if iteration < 0:
    vm.selectedIteration.val = 0
  elif maxIter >= 0 and iteration > maxIter:
    vm.selectedIteration.val = maxIter
  else:
    vm.selectedIteration.val = iteration

proc stepIterationForward*(vm: FlowVM) =
  ## The "next iteration" arrow of the loop control.
  ##
  ## Spec (`codetracer-specs/GUI/Debugging-Features/Omniscience-Flow.md`,
  ## "Loop Slider Control"): "Click arrows for previous/next" — one click is
  ## one iteration, never two (#595).
  if vm.actionSink.forwards("flow", "stepIterationForward", %*{}):
    return
  vm.selectIteration(nextIteration(vm.selectedIteration.val, vm.maxIteration()))

proc stepIterationBackward*(vm: FlowVM) =
  ## The "previous iteration" arrow of the loop control. See above.
  if vm.actionSink.forwards("flow", "stepIterationBackward", %*{}):
    return
  vm.selectIteration(previousIteration(vm.selectedIteration.val, vm.maxIteration()))

proc hoverStep*(vm: FlowVM; step: Option[int]) =
  ## Set the currently hovered step. Pass `none(int)` to clear.
  if vm.actionSink.forwards("flow", "hoverStep",
      %*{"step": sinkArg(step)}):
    return
  vm.hoveredStep.val = step

proc clickStep*(vm: FlowVM; step: int) =
  ## Navigate to the source location of the given flow step.
  ## Sends a jump command to the backend.
  if vm.actionSink.forwards("flow", "clickStep", %*{"step": step}):
    return
  let args = %*{
    "step": step,
    "flowMode": $vm.flowMode.val,
    "iteration": vm.selectedIteration.val,
  }
  discard vm.store.backend.send("ct/flow-jump", args)

proc toggleRawValues*(vm: FlowVM) =
  ## Toggle whether raw (unformatted) values are shown.
  if vm.actionSink.forwards("flow", "toggleRawValues", %*{}):
    return
  vm.showRawValues.val = not vm.showRawValues.val

func hasTree(v: FlowValueText): bool =
  ## Whether `v` carries a recorded value (a tree), presented or not.
  not v.value.isNil and v.value.kind != JNull

proc presentBand*(vm: FlowVM; first, last: int): int =
  ## Present, in place, the values of the flow's rows on source lines
  ## `first .. last`: the band a front-end is about to draw. Answers how many
  ## it placed (0 when the band was placed before); a value the window or
  ## another reader already presented is placed from the shared cache. The rows'
  ## storage is written without a notification: presenting caches a text,
  ## it does not change what the row says.
  if vm.isNil: return
  for i in 0 ..< vm.steps.value.len:
    let line = vm.steps.value[i].line
    if line < first or line > last:
      continue
    if vm.steps.value[i].beforeValue.len == 0 and vm.steps.value[i].before.hasTree and
       vm.steps.value[i].before.text.len == 0:
      present(vm.steps.value[i].before); inc result
    if vm.steps.value[i].afterValue.len == 0 and vm.steps.value[i].after.hasTree and
       vm.steps.value[i].after.text.len == 0:
      present(vm.steps.value[i].after); inc result

proc setSteps*(vm: FlowVM; steps: openArray[FlowStepEntry]) =
  vm.steps.val = @steps

# ---------------------------------------------------------------------------
# Consuming the `ct/load-flow` response
# ---------------------------------------------------------------------------

proc jsonInt(node: JsonNode; fallback: int = 0): int =
  ## Tolerant integer read.
  ##
  ## The backend's `RRTicks`/`Position`/`Iteration` are newtype structs, which
  ## serde serialises transparently as bare numbers, but the DAP transport has
  ## historically also delivered them as strings on some hosts. Accept both
  ## rather than silently producing 0, which would look exactly like the bug
  ## this ViewModel exists to catch.
  if node.isNil:
    return fallback
  case node.kind
  of JInt: wholeInt(node.getBiggestInt)
  of JFloat: int(node.getFloat)
  of JString:
    try: parseInt(node.getStr) except ValueError: fallback
  else: fallback

proc jsonTick(node: JsonNode; fallback: Tick): Tick =
  ## A tick, as `jsonInt` reads an int, whole on every backend (`json_ints.Tick`).
  if node.isNil:
    return fallback
  case node.kind
  of JInt: wholeTick(node.getBiggestInt)
  of JFloat: Tick(node.getFloat)
  of JString:
    try: Tick(parseBiggestInt(node.getStr)) except ValueError: fallback
  else: fallback

proc parseFlowLoop(node: JsonNode): FlowLoopInfo =
  result = FlowLoopInfo(first: -1, last: -1, registeredLine: -1)
  if node.isNil or node.kind != JObject:
    return
  result.first = jsonInt(node{"first"}, -1)
  result.last = jsonInt(node{"last"}, -1)
  result.registeredLine = jsonInt(node{"registeredLine"}, -1)
  let ticks = node{"rrTicksForIterations"}
  if not ticks.isNil and ticks.kind == JArray:
    for tick in ticks:
      result.rrTicksForIterations.add(jsonTick(tick, 0))

proc pickFocusedLoop(loops: seq[FlowLoopInfo]): int =
  ## Index of the loop whose control the user sees, or -1.
  ##
  ## Index 0 is the backend's `Loop::default()` placeholder — `ui/flow.nim`'s
  ## `createLoopStates` skips it for the same reason. Among the rest, take the
  ## first that actually recorded iterations; a window with a single loop (the
  ## common case, and the one the loop-control specs exercise) therefore
  ## resolves unambiguously, and a window with none yields -1.
  for index in 1 ..< loops.len:
    if loops[index].rrTicksForIterations.len > 0:
      return index
  -1

const NotTaken = 2
  ## `BranchState.NotTaken`'s ordinal on the wire (`Unknown, Taken, NotTaken`
  ## in `common_types/codetracer_features/flow.nim`). `insideUntakenBranch`
  ## names it through `mixin`, so this is the value it compares against here.
  ## `test_flow_line_facts.nim` asserts the ordinal against the enum itself, so
  ## a reordering of the enum fails a test rather than silently inverting
  ## which arms are dimmed.

const Taken = 1
  ## `BranchState.Taken`'s ordinal on the wire, the sibling of `NotTaken` above
  ## and named here for the same reason: `insideUntakenBranch` reaches it
  ## through `mixin`, so it has to be a symbol in THIS scope for the
  ## instantiation over `FlowLineWindow` to compile. It is read by the rule's
  ## "an arm entered anywhere outranks a sweep that says it was not" clause.
  ##
  ## Not having it here is a compile error and not a silent wrong answer:
  ## `nim js src/frontend/ui_js.nim` fails with *"undeclared identifier:
  ## 'Taken'"* pointing at `flow_line_rule.nim` from this file's instantiation.

const
  FlowWireNotTakenOrdinal* = NotTaken
    ## `NotTaken`, exported under a name that cannot capture the `mixin`, for
    ## the test that pins it.
  FlowWireTakenOrdinal* = Taken
    ## `Taken`, likewise. Pinned against the enum by `test_flow_line_facts.nim`,
    ## so a reordering of `BranchState` fails a test rather than quietly turning
    ## "this arm ran" into "this arm did not".

proc intKeyedTable[V](node: JsonNode; conv: proc (n: JsonNode): V): Table[int, V] =
  result = initTable[int, V]()
  if node.isNil or node.kind != JObject:
    return
  for k, v in node:
    try:
      result[parseInt(k)] = conv(v)
    except ValueError:
      discard  # a non-numeric key is not a line; the wire never sends one

proc intList(node: JsonNode): seq[int] =
  result = @[]
  if node.isNil or node.kind != JArray:
    return
  for n in node:
    if n.kind == JInt: result.add n.getInt

const FlowFinishedKind* = 3
  ## The wire's `FlowUpdateStateKind::FlowFinished` (db-backend `task.rs`:
  ## `FlowNotLoading`, `FlowWaitingForStart`, `FlowLoading`, `FlowFinished`).

proc flowLayoutWindowOf*(view: JsonNode; envelope: JsonNode = nil):
    FlowLayoutWindow

proc flowStyledLinesOf*(window: FlowLayoutWindow; finished: bool;
                        activeIterations: openArray[(int, int)] = @[]):
    seq[FlowStyledLine] =
  ## The shared dimming rule (`common/flow_line_rule.flowStyledLines`) over a
  ## decoded window — the rule the desktop editor styles its lines with.
  ## Instantiated HERE, where `NotTaken` / `Taken` are the wire's ordinals;
  ## a consumer that also sees the `BranchState` enum (the desktop renderer)
  ## calls this rather than instantiating the rule over ints itself.
  flowStyledLines(window, finished, activeIterations)

proc flowLineFactsOf*(window: FlowLayoutWindow): seq[FlowStyledLine] =
  ## The per-line facts of one decoded window. See `flowLineFacts`.
  result = flowStyledLines(window, finished = false)
  if window.branchesTaken.len > 0 and window.branchesTaken[0].len > 0:
    for header, state in window.branchesTaken[0][0].table:
      if state != 0 and header > window.location.functionFirst and
         header <= window.location.functionLast:
        result.add FlowStyledLine(position: header, kind: flskHit)
  result.sort(proc (a, b: FlowStyledLine): int = cmp(a.position, b.position))

proc flowLineFacts*(view: JsonNode): seq[FlowStyledLine] =
  ## The per-line facts of one wire view update, decided by the shared rule.
  ## Exported so a test can drive it with a real captured window.
  ##
  ## Two sources, one per kind of line, and neither is re-derived here:
  ##
  ##   * every line `flowStyledLines` classifies — the shared dimming rule;
  ##   * the arm HEADERS, which that rule deliberately skips because the
  ##     desktop editor paints them in a separate pass (`conditionStyleLines`).
  ##     A header whose state is `Taken` or `NotTaken` is a line whose test was
  ##     EVALUATED, so it ran — `GUI/Debugging-Features/Omniscience-Flow.md`
  ##     requires the header of a declined arm to stay undimmed for exactly
  ##     that reason. It is reported as `flskHit`. A header whose state is
  ##     `Unknown` carries no claim and is left out.
  ##
  ## Sorted by line, one entry per line.
  if view.isNil or view.kind != JObject:
    return @[]
  flowLineFactsOf(flowLayoutWindowOf(view))

proc activeLoopIterationForWindow*(window: FlowLayoutWindow; loopIdx: int;
                                   tick: int): int =
  ## Active 0-based iteration of `window.loops[loopIdx]` at `tick`.
  if loopIdx <= 0 or loopIdx >= window.loops.len:
    return 0
  let loop = window.loops[loopIdx]
  if loop.rrTicksForIterations.len > 0 and tick > 0:
    return activeIterationForTicks(loop.rrTicksForIterations, tick)
  max(0, loop.iteration)

proc flowBranchOutcomesOf*(window: FlowLayoutWindow; tick: int = 0):
    Table[int, bool] =
  ## Extract active branch outcomes (`1-based header line -> taken: bool`) from
  ## a decoded `FlowLayoutWindow` for outer branches `(0, 0)` plus each loop's
  ## active iteration at `tick`.
  result = initTable[int, bool]()
  let fnFirst = window.location.functionFirst
  let fnLast = window.location.functionLast
  let checkBounds = not (fnFirst <= 0 and fnLast <= 0)

  proc adoptTable(bt: FlowBranchTable; dst: var Table[int, bool]) =
    for lineNo, stateOrd in bt.table:
      if lineNo <= 0:
        continue
      if checkBounds and (lineNo < fnFirst or lineNo > fnLast):
        continue
      if stateOrd == Taken:
        dst[lineNo] = true
      elif stateOrd == NotTaken:
        dst[lineNo] = false

  if window.branchesTaken.len > 0 and window.branchesTaken[0].len > 0:
    adoptTable(window.branchesTaken[0][0], result)

  for loopIdx in 1 ..< window.branchesTaken.len:
    let iters = window.branchesTaken[loopIdx]
    if iters.len == 0:
      continue
    let activeIter =
      if loopIdx < window.loops.len:
        activeLoopIterationForWindow(window, loopIdx, tick)
      else: 0
    if activeIter >= 0 and activeIter < iters.len:
      adoptTable(iters[activeIter], result)

proc flowConditionVarValuesOf*(
    window: FlowLayoutWindow;
    branchOutcomes: Table[int, bool];
    tick: int = 0;
    sourceLines: openArray[string] = [];
    firstLine: int = 1;
    languageId: string = ""): Table[int, Table[string, string]] =
  ## Gather recorded Flow variable values up to each branch header line in
  ## `branchOutcomes` so compound boolean conditions (`a && b`, `a || b`,
  ## `a and b`, Noir `a & b`) highlight each evaluated sub-condition
  ## independently.
  result = initTable[int, Table[string, string]]()
  if branchOutcomes.len == 0:
    return

  # Map each loop index to its active iteration at `tick`.
  var activeIterByLoop = initTable[int, int]()
  for loopIdx in 1 ..< window.loops.len:
    activeIterByLoop[loopIdx] = activeLoopIterationForWindow(window, loopIdx, tick)

  proc loopOwningLine(lineNo: int): int =
    result = 0
    for loopIdx in 1 ..< window.loops.len:
      let lp = window.loops[loopIdx]
      if lp.first > 0 and lp.last >= lp.first and
         lineNo >= lp.first and lineNo <= lp.last:
        result = loopIdx

  for headerLine in branchOutcomes.keys:
    var vals = initTable[string, string]()
    let targetLoop = loopOwningLine(headerLine)
    let targetIter = activeIterByLoop.getOrDefault(targetLoop, 0)

    # Pass 1: outer (non-loop) steps up to `headerLine`.
    for si in 0 ..< window.steps.len:
      template st: untyped = window.steps[si]
      if st.loopIndex == 0 and st.line > 0 and st.line <= headerLine:
        for v in st.beforeValues:
          if v.expression.len > 0 and not v.value.isNil:
            vals[v.expression] = textOf(v)
        for v in st.afterValues:
          if v.expression.len > 0 and not v.value.isNil:
            vals[v.expression] = textOf(v)

    # Pass 2: steps inside the active `(targetLoop, targetIter)` up to `headerLine`.
    if targetLoop != 0:
      for si in 0 ..< window.steps.len:
        template st: untyped = window.steps[si]
        if st.loopIndex == targetLoop and st.iteration == targetIter and
           st.line > 0 and st.line <= headerLine:
          for v in st.beforeValues:
            if v.expression.len > 0 and not v.value.isNil:
              vals[v.expression] = textOf(v)
          for v in st.afterValues:
            if v.expression.len > 0 and not v.value.isNil:
              vals[v.expression] = textOf(v)

    # Pass 3: earlier proven branch conditions whose base variable was not mutated.
    if sourceLines.len > 0:
      for prevLine, prevTaken in branchOutcomes:
        if prevLine >= headerLine:
          continue
        let idx = prevLine - firstLine
        if idx < 0 or idx >= sourceLines.len:
          continue
        let cr = extractConditionRange(sourceLines[idx], languageId)
        if cr.found:
          let condExpr = sourceLines[idx][cr.startIdx ..< cr.endIdx].strip()
          if condExpr.len > 0 and not vals.hasKey(condExpr):
            let dotPos = condExpr.find('.')
            let baseIdent = if dotPos > 0: condExpr[0 ..< dotPos].strip() else: condExpr
            var mutated = false
            for si in 0 ..< window.steps.len:
              template st: untyped = window.steps[si]
              if st.loopIndex == targetLoop and
                 (targetLoop == 0 or st.iteration == targetIter) and
                 st.line > prevLine and st.line <= headerLine:
                for v in st.afterValues:
                  if v.expression == condExpr or v.expression == baseIdent:
                    mutated = true
                    break
              if mutated:
                break
            if not mutated:
              vals[condExpr] = if prevTaken: "true" else: "false"

    result[headerLine] = vals

proc flowConditionHighlightsOf*(
    window: FlowLayoutWindow;
    pathOrLang: string;
    sourceLines: openArray[string];
    tick: int = 0;
    firstLine: int = 1;
    astExtractor: AstConditionExtractor = nil):
    Table[int, seq[ConditionHighlightSpan]] =
  ## Plan per-condition inline Flow highlight spans for `sourceLines` (starting
  ## at 1-based `firstLine`) from a decoded `FlowLayoutWindow`.
  let outcomes = flowBranchOutcomesOf(window, tick)
  if outcomes.len == 0:
    return initTable[int, seq[ConditionHighlightSpan]]()
  let varsByLine = flowConditionVarValuesOf(
    window, outcomes, tick, sourceLines, firstLine, pathOrLang)
  computeFileConditionHighlights(
    sourceLines, pathOrLang, outcomes, varsByLine,
    firstLine = firstLine, astExtractor = astExtractor)

proc flowConditionHighlights*(
    flow: FlowVM;
    path: string;
    sourceLines: openArray[string];
    tick: int = 0;
    visible: bool = true;
    firstLine: int = 1;
    astExtractor: AstConditionExtractor = nil):
    Table[int, seq[ConditionHighlightSpan]] =
  ## Shared ViewModel entry point for per-condition inline Flow highlights,
  ## consumed identically by `editor_surface`, Desktop GUI, and CodeTracer TUI.
  if flow.isNil or not visible or sourceLines.len == 0:
    return initTable[int, seq[ConditionHighlightSpan]]()
  let window = flow.layoutWindow.val
  let langOrPath =
    if path.len > 0: path
    elif window.highLevelPath.len > 0: window.highLevelPath
    else: window.path
  flowConditionHighlightsOf(
    window, langOrPath, sourceLines, tick,
    firstLine = firstLine, astExtractor = astExtractor)

const
  FlowWriteEventKinds = {1, 14}
    ## `EventLogKind.Write` (1) and `EventLogKind.WriteStderr` (14): output
    ## events that should never render as empty `"" <stdout>` inline chips.

func isSyntheticFlowExpression*(name: string; value: JsonNode): bool =
  ## Filter out Noir compiler-desugared `FmtStr` fragments and raw string
  ## literal tokens that are not real user variables.
  let trimmed = name.strip()
  if trimmed.len == 0:
    return true
  if (trimmed.startsWith("\"") and trimmed.endsWith("\"")) or
      trimmed.startsWith("f\"") or '\n' in name or '\r' in name:
    return true
  if not value.isNil and value.kind == JObject:
    let typ = value{"typ"}
    if not typ.isNil and typ.kind == JObject:
      let langType = typ{"langType"}.getStr("")
      if langType.startsWith("FmtStr") or langType.startsWith("fmtstr"):
        return true
  false

const
  FlowReturnExpression = "return"
    ## The pseudo-expression a step records its return value under.
  NoneValueKind = 30
    ## `TypeKind.None` (`common_types`): void / no-return sentinel emitted by
    ## the flow preloader on boundary steps (`flow_preloader.rs::add_return_value`).

proc flowValueOf(name: string; value: JsonNode): FlowValueText =
  ## One recorded value: its tree, NOT YET PRESENTED. Its text is presented
  ## when a reader first asks for it (`flow_layout.textOf`), or with the band
  ## of lines it is on (`presentLines`): decoding a window presented every
  ## value of every step, 3.2 s of the Pascal sudoku flow load's 13.3 s
  ## main-thread task (Omniscience-Flow.md "A flow value is presented when
  ## it is drawn").
  result = FlowValueText(expression: name)
  if value.isNil or value.kind == JNull:
    return
  result.value = value
  result.presented = FlowPresented()

proc flowReturnValueOf(value: JsonNode): FlowValueText =
  ## A step's recorded return value. A `TypeKind.None` (`kind == 30`) sentinel
  ## means no return value was recorded — never present it as `return nil`
  ## (matches `flowWindowReturnsOf` and `replay_data_store.callReturnTextOf`).
  if value.isNil or value.kind != JObject or
     value{"kind"}.getInt(-1) == NoneValueKind:
    return FlowValueText(expression: FlowReturnExpression)
  flowValueOf(FlowReturnExpression, value)

proc flowValueList(node: JsonNode): seq[FlowValueText] =
  if node.isNil or node.kind != JObject: return
  # `mpairs`, not `pairs`: `pairs` takes the table by value, and copied it
  # whole for every step decoded (codetracer-pm issue
  # 2026-12-04-std-json-object-iterators-copy-the-whole-table-on-every-object-visited).
  for name, value in node.fields.mpairs:
    if name == FlowReturnExpression: continue
    if isSyntheticFlowExpression(name, value): continue
    result.add flowValueOf(name, value)

proc flowLayoutLoopOf(node, passes: JsonNode): FlowLayoutLoop =
  result = FlowLayoutLoop(first: -1, last: -1, registeredLine: -1)
  if node.isNil or node.kind != JObject: return
  proc ints(n: JsonNode): seq[int] =
    if n.isNil or n.kind != JArray: return
    for item in n: result.add jsonInt(item, 0)
  proc ticks(n: JsonNode): seq[Tick] =
    if n.isNil or n.kind != JArray: return
    for item in n: result.add jsonTick(item, 0)
  result.first = jsonInt(node{"first"}, -1)
  result.last = jsonInt(node{"last"}, -1)
  result.registeredLine = jsonInt(node{"registeredLine"}, -1)
  result.base = jsonInt(node{"base"}, 0)
  result.baseIteration = jsonInt(node{"baseIteration"}, 0)
  result.internal = ints(node{"internal"})
  result.stepCounts = ints(node{"stepCounts"})
  result.rrTicksForIterations = ticks(node{"rrTicksForIterations"})
  result.iteration = jsonInt(node{"iteration"}, 0)
  if passes.isNil or passes.kind != JArray: return
  for pass in passes:
    var entries: seq[tuple[line: int, stepCount: int]] = @[]
    # A pass is `{table: {line: stepCount}}` on the wire; a bare table is
    # accepted too.
    let table = if pass.kind == JObject and pass.hasKey("table"): pass{"table"}
                else: pass
    if not table.isNil and table.kind == JObject:
      for line, stepCount in table:
        entries.add (line: (try: parseInt(line) except ValueError: 0),
                     stepCount: jsonInt(stepCount, 0))
    result.iterationSteps.add entries

proc flowEventsOf(node: JsonNode): seq[FlowLayoutEvent] =
  ## A step's events as the engine recorded them: the text is the program's
  ## own output, line breaks and all, and a blank write is kept. A chip that
  ## draws an event on one line presents it there (`sanitizeInlineFlowText`,
  ## and no chip for a blank write): `flowStepEventsOf` for the terminal and
  ## GPUI, `ui/flow.flowEventValue` for the desktop.
  if node.isNil or node.kind != JArray: return
  for ev in node:
    if ev.kind != JObject: continue
    result.add FlowLayoutEvent(kind: jsonInt(ev{"kind"}, -1),
                               text: ev{"text"}.getStr(""),
                               metadata: ev{"metadata"}.getStr(""))

proc flowBranchTableOf(node: JsonNode): FlowBranchTable =
  result.table = intKeyedTable[int](node{"table"},
    proc (n: JsonNode): int = jsonInt(n, 0))
  result.extents = intKeyedTable[FlowBranchExtent](node{"extents"},
    proc (n: JsonNode): FlowBranchExtent =
      FlowBranchExtent(firstLine: n{"firstLine"}.getInt(0),
                       lastLine: n{"lastLine"}.getInt(0)))

proc flowLayoutWindowOf*(view: JsonNode; envelope: JsonNode = nil):
    FlowLayoutWindow =
  ## One `FlowViewUpdate` view (`viewUpdates[i]`) decoded: the whole window
  ## every surface draws from — the steps with their recorded values and
  ## events, the loops with their passes, the per-line facts the line styling
  ## reads, and which call and tick the window is of. `position` is the
  ## step's source line; `loops` and `loopIterationSteps` are index-aligned
  ## (entry `i` is loop `i`'s passes). `envelope` is the `FlowUpdate` the view
  ## came in (its `location` and `finished`); without it the view's own
  ## location is used.
  ##
  ## The one decoder of the wire's window (Shared-DOM-Front-Ends D7.4 (b)):
  ## the desktop's inline flow, the terminal's and GPUI's overlays and the
  ## VS Code host all read what this returns.
  result = FlowLayoutWindow(tabSize: 4)
  if view.isNil or view.kind != JObject: return
  var location = view{"location"}
  if not envelope.isNil and envelope.kind == JObject and
     not envelope{"location"}.isNil and envelope{"location"}.kind == JObject:
    location = envelope{"location"}
  if not location.isNil and location.kind == JObject:
    result.key = location{"key"}.getStr("")
    result.path = location{"path"}.getStr("")
    result.highLevelPath = location{"highLevelPath"}.getStr("")
    result.functionName = location{"functionName"}.getStr("")
    result.rrTicks = jsonInt(location{"rrTicks"}, 0)
  # The function extent is the VIEW's: a view of another file (the target
  # source, the instructions) has its own.
  let viewLocation = view{"location"}
  if not viewLocation.isNil and viewLocation.kind == JObject:
    result.location = FlowWindowSpan(
      functionFirst: jsonInt(viewLocation{"functionFirst"}, 0),
      functionLast: jsonInt(viewLocation{"functionLast"}, 0))
  if not envelope.isNil and envelope.kind == JObject:
    # `finished`, or the engine's own `status.kind == FlowFinished` (3): an
    # engine before db-backend set `finished` on success said it only there.
    let status = envelope{"status"}
    result.finished = envelope{"finished"}.getBool(false) or
      (not status.isNil and status.kind == JObject and
       status{"kind"}.getInt(-1) == FlowFinishedKind)
  result.commentLines = intList(view{"commentLines"})
  result.relevantStepCount = intList(view{"relevantStepCount"})
  let branches = view{"branchesTaken"}
  if not branches.isNil and branches.kind == JArray:
    for group in branches:
      var row: seq[FlowBranchTable] = @[]
      if group.kind == JArray:
        for entry in group:
          row.add flowBranchTableOf(entry)
      result.branchesTaken.add row
  result.positionStepCounts = intKeyedTable[seq[int]](
    view{"positionStepCounts"}, proc (n: JsonNode): seq[int] = intList(n))
  let passesByLoop = view{"loopIterationSteps"}
  let loopNodes = view{"loops"}
  if not loopNodes.isNil and loopNodes.kind == JArray:
    var index = 0
    for loopNode in loopNodes:
      let passes =
        if not passesByLoop.isNil and passesByLoop.kind == JArray and
           index < passesByLoop.len: passesByLoop[index]
        else: nil
      result.loops.add flowLayoutLoopOf(loopNode, passes)
      inc index
  let stepNodes = view{"steps"}
  if stepNodes.isNil or stepNodes.kind != JArray: return
  for st in stepNodes:
    if st.isNil or st.kind != JObject: continue
    var order: seq[string] = @[]
    let orderNode = st{"exprOrder"}
    if not orderNode.isNil and orderNode.kind == JArray:
      for e in orderNode:
        if e.kind == JString: order.add e.getStr
    let before = st{"beforeValues"}
    let after = st{"afterValues"}
    let beforeRet = flowReturnValueOf(
      if before.isNil or before.kind != JObject: nil
      else: before{FlowReturnExpression})
    let afterRet = flowReturnValueOf(
      if after.isNil or after.kind != JObject: nil
      else: after{FlowReturnExpression})
    if beforeRet.value.isNil and afterRet.value.isNil and
       FlowReturnExpression in order:
      var filteredOrder: seq[string] = @[]
      for expr in order:
        if expr != FlowReturnExpression:
          filteredOrder.add expr
      order = filteredOrder
    result.steps.add FlowLayoutStep(
      stepCount: jsonInt(st{"stepCount"}, 0),
      line: jsonInt(st{"position"}, 0),
      loopIndex: jsonInt(st{"loop"}, 0),
      iteration: jsonInt(st{"iteration"}, 0),
      rrTicks: jsonInt(st{"rrTicks"}, 0),
      exprOrder: order,
      beforeValues: flowValueList(before),
      afterValues: flowValueList(after),
      beforeReturn: beforeRet,
      afterReturn: afterRet,
      events: flowEventsOf(st{"events"}),
      originSummaries: st{"originSummaries"})

proc flowStepFileOf(view: JsonNode): string =
  ## The base name of the file a view's steps are in, for the rows' location.
  if view.isNil or view.kind != JObject: return
  let loc = view{"location"}
  var file = ""
  if not loc.isNil and loc.kind == JObject:
    file = loc{"highLevelPath"}.getStr("")
    if file.len == 0: file = loc{"path"}.getStr("")
  file[file.rfind('/') + 1 .. ^1]

proc beforeText*(s: FlowStepEntry): string =
  ## The row's text before the step: its own, or its value's, presented now
  ## if no band presented it.
  if s.beforeValue.len > 0: s.beforeValue else: textOf(s.before)

proc afterText*(s: FlowStepEntry): string =
  if s.afterValue.len > 0: s.afterValue else: textOf(s.after)

func hasBefore*(s: FlowStepEntry): bool =
  ## Whether the row has a value before the step, without presenting it.
  s.beforeValue.len > 0 or s.before.hasTree

func hasAfter*(s: FlowStepEntry): bool =
  s.afterValue.len > 0 or s.after.hasTree

proc beforeRecordedOf*(s: FlowStepEntry): PValue =
  if not s.beforeRecorded.isNil: s.beforeRecorded
  elif s.before.hasTree: json_adapter.toPValue(s.before.value)
  else: nil

proc afterRecordedOf*(s: FlowStepEntry): PValue =
  if not s.afterRecorded.isNil: s.afterRecorded
  elif s.after.hasTree: json_adapter.toPValue(s.after.value)
  else: nil

proc flowStepEntriesOf*(window: FlowLayoutWindow; file: string):
    seq[FlowStepEntry] =
  ## The window's steps as the flow pane's rows: one row per step and
  ## expression, in the order the engine evaluated them (`exprOrder`), with the
  ## value before and after the step. Nothing is presented here: a row
  ## carries the window's values, presented when read or with their band.
  # By index, as every walk over a window's steps must be: on the JS backend
  # `for st in window.steps` copies each step, values and all.
  proc find(values: seq[FlowValueText]; ret: FlowValueText;
            expr: string): FlowValueText =
    if expr == FlowReturnExpression:
      return ret
    for i in 0 ..< values.len:
      if values[i].expression == expr:
        return values[i]
  for si in 0 ..< window.steps.len:
    template st: untyped = window.steps[si]
    var order = st.exprOrder
    if order.len == 0:
      for v in st.afterValues: order.add v.expression
      if not st.afterReturn.value.isNil: order.add FlowReturnExpression
      order.sort()
    for expr in order:
      if expr.len == 0: continue
      let b = find(st.beforeValues, st.beforeReturn, expr)
      let a = find(st.afterValues, st.afterReturn, expr)
      result.add FlowStepEntry(
        step: st.stepCount,
        location: file & ":" & $st.line,
        line: st.line,
        expression: expr,
        before: b,
        after: a,
        loop: st.loopIndex,
        iteration: st.iteration)

proc flowStepEntriesOf*(view: JsonNode): seq[FlowStepEntry] =
  ## `flowStepEntriesOf` over one wire view, decoded once.
  if view.isNil or view.kind != JObject: return
  flowStepEntriesOf(flowLayoutWindowOf(view), flowStepFileOf(view))

proc flowWindowReturnsOf*(view: JsonNode): seq[FlowWindowReturn] =
  ## The values the window's steps returned. A `None` return (no value) is not
  ## one.
  if view.isNil or view.kind != JObject: return
  let stepNodes = view{"steps"}
  if stepNodes.isNil or stepNodes.kind != JArray: return
  for st in stepNodes:
    if st.isNil or st.kind != JObject: continue
    var text = ""
    for field in ["afterValues", "beforeValues"]:
      let map = st{field}
      if map.isNil or map.kind != JObject: continue
      let value = map{FlowReturnExpression}
      if value.isNil or value.kind != JObject: continue
      if value{"kind"}.getInt(-1) == NoneValueKind: continue
      text = presentFlowValue(value).text
      if text.len > 0: break
    if text.len > 0:
      result.add FlowWindowReturn(line: jsonInt(st{"position"}, 0),
        loop: jsonInt(st{"loop"}, 0), iteration: jsonInt(st{"iteration"}, 0),
        text: text)

proc flowStepEventsOf*(view: JsonNode): seq[FlowStepEvent] =
  ## The window's steps' events, named as `ui/flow.nim`'s `flowEventValue`
  ## names them; a kind it draws no chip for is left out. Each is a chip's
  ## text, as `flowEventValue` presents it: on one line
  ## (`sanitizeInlineFlowText`), and no chip for a blank write.
  if view.isNil or view.kind != JObject: return
  let steps = view{"steps"}
  if steps.isNil or steps.kind != JArray: return
  var file = ""
  let loc = view{"location"}
  if not loc.isNil and loc.kind == JObject:
    file = loc{"highLevelPath"}.getStr("")
    if file.len == 0: file = loc{"path"}.getStr("")
  let base = file[file.rfind('/') + 1 .. ^1]
  for st in steps:
    if st.kind != JObject: continue
    let events = st{"events"}
    if events.isNil or events.kind != JArray: continue
    for ev in events:
      if ev.kind != JObject: continue
      # `EventLogKind`'s ordinals (`common_types/codetracer_features/events`).
      let kind = jsonInt(ev{"kind"}, -1)
      let name = case kind
                 of 0, 1: "stdout"
                 of 3, 4: "stdin"
                 of 11: "error"
                 of 13: ev{"metadata"}.getStr("")
                 of 14: "stderr"
                 else: ""
      if name.len == 0: continue
      let text = sanitizeInlineFlowText(ev{"text"}.getStr(""))
      if kind in FlowWriteEventKinds and text.strip().len == 0: continue
      result.add FlowStepEvent(
        step: jsonInt(st{"stepCount"}, 0),
        location: base & ":" & $jsonInt(st{"position"}, 0),
        name: name,
        text: text,
        loop: jsonInt(st{"loop"}, 0),
        iteration: jsonInt(st{"iteration"}, 0))

proc applyDiffFlowUpdate*(vm: FlowVM; response: JsonNode): bool {.discardable.} =
  ## Adopt the answer to the `diff` query: the flow of the recording's
  ## changed lines (`diffStyledLines`, `diffSteps`). The call window is left
  ## as it is. Whether it was adopted: an error update is not.
  let viewUpdates = response{"viewUpdates"}
  if response{"error"}.getBool(false) or viewUpdates.isNil or
     viewUpdates.kind != JArray or viewUpdates.len == 0:
    vm.diffLoadingState.val = lsError
    return
  var lines: seq[FlowStyledLine] = @[]
  var steps: seq[FlowStepEntry] = @[]
  for view in viewUpdates:
    lines.add flowLineFacts(view)
    steps.add flowStepEntriesOf(view)
  vm.diffStyledLines.val = lines
  vm.diffSteps.val = steps
  vm.diffLoadingState.val = lsIdle
  true

proc applyFlowUpdate*(vm: FlowVM; response: JsonNode): bool {.discardable.} =
  ## Adopt a `ct/load-flow` response. Whether it was adopted: an error update,
  ## or one that cannot be read, is not.
  ##
  ## The critical line is the last one. A flow window is (re)loaded on every
  ## debugger move, and in the Karax UI a brand-new component is constructed
  ## for it, so whatever iteration the user had selected before the move is
  ## gone. If the new window is adopted without re-deriving the selection, the
  ## counter shows iteration 0 for as long as the session lasts however far
  ## into the loop the debugger actually is — issue #593 — and the next click
  ## on the "next" arrow computes `0 + 1` and jumps the user back to iteration
  ## 1 — issue #595. Re-deriving it from `location.rrTicks`, which the backend
  ## sends alongside the window, is what keeps the two in agreement.
  if response.isNil or response.kind != JObject:
    vm.loadingState.val = lsError
    return
  # Every step value whole before anything reads one; an encoding this
  # reader does not know is an error, not a window of empty values.
  let unreadable = restoreElidedFlowValues(response)
  if unreadable.len > 0:
    echo "FlowVM: ", unreadable
    if isDiffFlowUpdate(response): vm.diffLoadingState.val = lsError
    else: vm.loadingState.val = lsError
    return
  # A DIFF FLOW IS NOT THE CALL WINDOW. It arrives on the same event, and
  # adopting it here replaced the window of the call the debugger is in with
  # the changed lines of the whole recording.
  if isDiffFlowUpdate(response):
    return vm.applyDiffFlowUpdate(response)

  let viewUpdates = response{"viewUpdates"}
  if viewUpdates.isNil or viewUpdates.kind != JArray or viewUpdates.len == 0:
    vm.loadingState.val = lsError
    return

  # The backend returns one view update per `EditorView`; the source view is
  # first and is the only one the loop control is rendered on.
  let view = viewUpdates[0]

  var loops: seq[FlowLoopInfo] = @[]
  let loopsNode = view{"loops"}
  if not loopsNode.isNil and loopsNode.kind == JArray:
    for loopNode in loopsNode:
      loops.add(parseFlowLoop(loopNode))

  # `location` on the envelope is the debugger's position this window was
  # computed for; fall back to the view's own copy.
  var locationNode = response{"location"}
  if locationNode.isNil or locationNode.kind != JObject:
    locationNode = view{"location"}
  let ticks = jsonInt(if locationNode.isNil: nil else: locationNode{"rrTicks"}, 0)

  let focused = pickFocusedLoop(loops)

  vm.loops.val = loops
  vm.focusedLoop.val = focused
  var windows: seq[FlowLayoutWindow] = @[]
  for viewNode in viewUpdates:
    windows.add flowLayoutWindowOf(viewNode, response)
  vm.styledLines.val = flowLineFactsOf(windows[0])
  # PLAT-41: THE STEPS ARE KEPT. The flow pane's rows are the window's own
  # steps, and until 2026-09-23 this function adopted the loops and the line
  # facts and dropped the steps on the floor, so the pane said "no flow steps
  # have been loaded" beside an editor drawing the same window's overlay.
  vm.steps.val = flowStepEntriesOf(windows[0], flowStepFileOf(view))
  vm.events.val = flowStepEventsOf(view)
  vm.layoutWindows.val = windows
  vm.layoutWindow.val = windows[0]
  vm.windowReturns.val = flowWindowReturnsOf(view)
  # The window's file and function are the same on the envelope's location
  # and the view's own; whichever is populated is taken.
  proc locationField(field: string): string =
    for node in [response{"location"}, view{"location"}]:
      if not node.isNil and node.kind == JObject:
        let v = node{field}.getStr("")
        if v.len > 0: return v
    ""
  vm.windowPath.val = locationField("path")
  vm.windowFunction.val = locationField("functionName")
  vm.windowRRTicks.val = ticks
  vm.iterationCount.val =
    if focused >= 0: loops[focused].rrTicksForIterations.len else: 0
  vm.loadingState.val = lsIdle
  inc vm.appliedWindows
  result = true

  if focused >= 0:
    vm.selectedIteration.val =
      activeIterationForTicks(loops[focused].rrTicksForIterations, ticks)
  else:
    vm.selectedIteration.val = 0

# ---------------------------------------------------------------------------
# The requests and their answers
# ---------------------------------------------------------------------------

proc retire(requests: FlowRequests; request: FlowRequest) =
  ## Forget `request`: nothing more is to come for it.
  for i, r in requests.list:
    if r == request:
      requests.list.delete(i)
      return

proc settle(vm: FlowVM; requests: FlowRequests; request: FlowRequest;
            applied: bool; timedOut = false) =
  ## Tell `request` its outcome, once.
  if request.told:
    return
  request.told = true
  if requests == vm.callRequests:
    vm.lastCallFlowTimedOut = timedOut
  if not request.onDone.isNil:
    request.onDone(applied)

proc showsItsState(vm: FlowVM; request: FlowRequest): bool =
  ## Whether the panel shows `request`'s state: nothing newer was asked, and
  ## the ViewModel is alive.
  not request.replaced and not vm.isDisposed

proc answer(vm: FlowVM; requests: FlowRequests; request: FlowRequest;
            update: JsonNode) =
  ## Take `update` for `request`'s answer.
  ## `request` must be the caller's own reference, never a loop variable over
  ## `requests.list`: that one borrows the slot which retiring frees.
  request.answered = true
  if request.acknowledged:
    requests.retire(request)
  var applied = false
  try:
    if vm.showsItsState(request):
      applied = vm.applyFlowUpdate(update)
    elif not request.acknowledged:
      request.held = update
  finally:
    # Also when an effect of the new window raises: a request that is never
    # told would leave its load in flight.
    vm.settle(requests, request, applied)

proc requestAfter(requests: FlowRequests; request: FlowRequest): FlowRequest =
  ## The request sent next after `request`, or nil.
  for i, r in requests.list:
    if r == request:
      return if i + 1 < requests.list.len: requests.list[i + 1] else: nil

proc oldestUnanswered(requests: FlowRequests): FlowRequest =
  ## The request that the next event answers, or nil. None while every request
  ## left has timed out: no reply is to come that could tell whose the event
  ## is, and the latest window is the one to show.
  var live = false
  for r in requests.list:
    if not r.timedOut: live = true
    if result.isNil and not r.answered: result = r
  if not live: result = nil

proc passOn(vm: FlowVM; requests: FlowRequests; request: FlowRequest) =
  ## The event held for `request` was not its answer: hand it to the next
  ## request, whose own held event moves on in turn.
  var update = request.held
  if update.isNil:
    return
  request.held = nil
  var later = requests.requestAfter(request)
  while not later.isNil:
    if not later.answered:
      vm.answer(requests, later, update)
      return
    if later.held.isNil:
      return   # the panel has shown its answer
    swap(update, later.held)
    later = requests.requestAfter(later)

proc adoptFlowEvent(vm: FlowVM; update: JsonNode) =
  ## A `ct/updated-flow` event. It answers the oldest request of its query
  ## that has no answer. One that no request waits for is adopted all the same:
  ## another sender's, or the late answer of a request that timed out.
  if vm.isDisposed:
    return
  let requests =
    if isDiffFlowUpdate(update): vm.diffRequests else: vm.callRequests
  let request = requests.oldestUnanswered()
  if request.isNil:
    vm.applyFlowUpdate(update)
  else:
    vm.answer(requests, request, update)

proc forgetTimedOut(requests: FlowRequests; request: FlowRequest;
                    held: bool) =
  ## `request` got its reply, and replies come in order: nothing more comes
  ## for the timed-out requests ahead of it. `held`: also for one that holds
  ## an event, which may be a later request's.
  var kept: seq[FlowRequest] = @[]
  var ahead = true
  for r in requests.list:
    if r == request: ahead = false
    if not (ahead and r.timedOut and (held or r.held.isNil)):
      kept.add r
  requests.list = kept

proc failed(vm: FlowVM; requests: FlowRequests; request: FlowRequest;
            timedOut = false) =
  ## `request` got no flow. The panel shows it only while it is the newest: a
  ## request that a newer one superseded is refused by the engine, and showing
  ## that as an error would flip the panel while the flow of the stop on
  ## screen loads.
  vm.passOn(requests, request)
  if timedOut and not request.answered:
    request.timedOut = true
  else:
    requests.retire(request)
  if not request.told and vm.showsItsState(request):
    if requests == vm.diffRequests: vm.diffLoadingState.val = lsError
    else: vm.loadingState.val = lsError
  vm.settle(requests, request, false, timedOut)

proc holderBefore(requests: FlowRequests; request: FlowRequest): FlowRequest =
  ## The oldest request ahead of `request` that an event is held for, or nil.
  for older in requests.list:
    if older == request:
      return nil
    if not older.held.isNil:
      return older

proc moveHeldOn(vm: FlowVM; requests: FlowRequests; request: FlowRequest) =
  ## No reply is to come for a request ahead of `request`: the events held
  ## there move on, until none is held ahead of it.
  while true:
    let holder = requests.holderBefore(request)
    if holder.isNil: break
    vm.passOn(requests, holder)

proc windowOfReply(response: JsonNode): JsonNode =
  ## The flow a `ct/load-flow` reply carries, bare or under a DAP envelope's
  ## `body`; nil when it carries none. An engine that predates the
  ## acknowledgement, or a backend-manager that turns the event into the
  ## reply, answers so.
  if response.isNil or response.kind != JObject:
    return nil
  result = response
  if result{"viewUpdates"}.isNil and not result{"body"}.isNil:
    result = result["body"]
  if result.kind != JObject or result{"viewUpdates"}.isNil:
    result = nil

proc adoptReply(vm: FlowVM; requests: FlowRequests; request: FlowRequest;
                response: JsonNode) =
  ## The reply to `request`. After its event it only ends the request; ahead
  ## of the event (an asynchronous transport) the request goes on waiting.
  if vm.isDisposed:
    vm.failed(requests, request)
    return
  var window = windowOfReply(response)
  if requests == vm.diffRequests and not isDiffFlowUpdate(window):
    window = nil   # not the diff's flow
  if not window.isNil or isFlowAcknowledgement(response):
    # Replies come in the order of the requests, so no reply is to come for an
    # older one that still holds an event: it was lost, with an engine that was
    # restarted for one, or timed out. The events move on by one request, also
    # when this one has one already: that is then the next one's.
    vm.moveHeldOn(requests, request)
    requests.forgetTimedOut(request, held = true)
    request.acknowledged = true
    if not request.answered and not window.isNil:
      vm.answer(requests, request, window)
    elif request.answered:
      requests.retire(request)
    return
  if request.answered and not response.isNil and response.kind == JObject and
     response{"success"}.getBool(false):
    # A success that says nothing more, after the event.
    requests.retire(request)
    return
  # A refusal, or a reply that is neither the window nor the acknowledgement —
  # which is how a body-only transport presents a refusal or a timeout. No
  # event will follow it.
  let timedOut = not response.isNil and response.kind == JObject and
    response{"timedOut"}.getBool(false)
  if not timedOut:
    requests.forgetTimedOut(request, held = false)
  elif not request.replaced:
    # No reply is left that could tell whose a held event is: show it.
    vm.moveHeldOn(requests, request)
  vm.failed(requests, request, timedOut)

proc sendRequest(vm: FlowVM; requests: FlowRequests; args: JsonNode;
                 onDone: proc(applied: bool) {.closure.};
                 onLost: proc() = nil) =
  ## Send `ct/load-flow` with `args` as the newest request of its query.
  ## `onLost` runs when the transport fails the request that the panel shows.
  for older in requests.list:
    older.replaced = true
  let request = FlowRequest(onDone: onDone)
  requests.list.add request
  let lost = proc() =
    if not request.told and vm.showsItsState(request) and not onLost.isNil:
      onLost()
    vm.failed(requests, request)
  let sending =
    try: vm.store.backend.send("ct/load-flow", args)
    except CatchableError:
      # A transport that raises instead of answering (the terminal hosts'
      # stdio backend, on a stall or an interrupt): the load fails as a
      # transport failure would, and the error goes on to the caller.
      lost()
      raise
  onComplete(sending,
    proc(response: JsonNode) = vm.adoptReply(requests, request, response),
    proc(message: string) = lost())

proc requestWindow*(vm: FlowVM;
                    onDone: proc(applied: bool) {.closure.} = nil) =
  ## Ask the engine for the flow window of the stop the store is at, in the
  ## VM's view granularity, and adopt the answer. `onDone` is told whether a
  ## window was adopted for this request. Called by the session's stop loader
  ## once per stop (`spFlow`); does nothing before the debugger has a tick.
  ##
  ## `CtLoadFlowArguments` (src/db-backend/src/task.rs) requires `flowMode`
  ## and `location`; `rrTicks` lives inside `location`. `wireMode` is the
  ## engine's vocabulary (`engineFlowModeWireName`): all three view
  ## granularities are the same `call` query.
  let store = vm.store
  let ticks = store.debugger.val.rrTicks
  if ticks == 0'u64:
    if not onDone.isNil: onDone(false)
    return
  let position = store.debugger.val.location
  # The engine's vocabulary, never this panel's: `$vm.flowMode.val` would put
  # the view granularity (`fmLine`, `fmFunction`) on the wire, which the
  # engine refuses (`FlowMode::from_wire_name`). The stop loader's dedup keys
  # on the VIEW mode instead, so switching granularity still asks again.
  let wireMode = engineFlowModeWireName(vm.flowMode.val)
  let args = %*{
    "flowMode": wireMode,
    "location": {
      "path": position.file,
      "line": position.line,
      "rrTicks": ticks,
      "callstackDepth": position.callstackDepth,
    },
  }
  vm.loadingState.val = lsLoading
  # Consume the answer. Firing the request and dropping it is what made every
  # loop-iteration assertion at this layer vacuous; see the module header.
  let vmRef = vm
  vm.sendRequest(vm.callRequests, args, onDone,
    onLost = proc() =
      # A failed flow load must not leave a stale window's loop shape in
      # place attributed to the new position.
      vmRef.loops.val = @[]
      vmRef.focusedLoop.val = -1
      vmRef.iterationCount.val = 0)

proc requestDiffFlow*(vm: FlowVM;
                      onDone: proc(applied: bool) {.closure.} = nil) =
  ## Ask the engine for the trace diff's flow (`ct/load-flow` with the `diff`
  ## query) and adopt it into the diff signals. `onDone` is told whether it
  ## was adopted. The engine serves it from the diff index written at record
  ## time, so it names no position; `CtLoadFlowArguments` still requires a
  ## `location`, and an empty one is what the desktop's editor sent. Like the
  ## call flow, it is answered on the `ct/updated-flow` event (routed by its
  ## `mode`), and the reply is an acknowledgement (`isFlowAcknowledgement`).
  vm.diffLoadingState.val = lsLoading
  vm.sendRequest(vm.diffRequests, %*{
    "flowMode": FlowModeWireDiff,
    "location": {"path": "", "line": 0, "rrTicks": 0, "callstackDepth": 0}},
    onDone)

proc flowEventsOwed*(vm: FlowVM): bool =
  ## Whether a flow request this ViewModel sent may still be answered on a
  ## `ct/updated-flow` event: its reply has not arrived, or the reply was the
  ## acknowledgement and the event has not. A host that filters the events
  ## it delivers keeps `ct/updated-flow` while this holds
  ## (Uniform-WASM-Core.md §11.4): the event settles the oldest owed
  ## request, so one dropped would settle the next window against the wrong
  ## request.
  ## A request that timed out owes none: what comes late is adopted if it is
  ## delivered, and nothing waits for it.
  if vm.isNil:
    return false
  for requests in [vm.callRequests, vm.diffRequests]:
    for request in requests.list:
      if not request.timedOut:
        return true

# ---------------------------------------------------------------------------
# Factory
# ---------------------------------------------------------------------------

proc createFlowVM*(store: ReplayDataStore): FlowVM =
  ## Create a FlowVM inside a reactive root owned by `withViewModel`.
  ## The reactive root is disposed via `vm.dispose()`.
  ##
  ## Sets up:
  ## 1. Mutable signals with sensible defaults
  ## 2. Derived memos for `isLoading` and `totalIterations`
  ## 3. The `ct/updated-flow` event handler that adopts a window (the window
  ##    is ASKED for by the session's stop loader, `requestWindow`)
  withViewModel proc(dispose: proc()): FlowVM =
    let flowMode = createSignal(fmCall)
    let selectedIteration = createSignal(0)
    let hoveredStep = createSignal(none(int))
    let showRawValues = createSignal(false)

    # Internal flow state (not yet in ReplayDataStore).
    let iterationCount = createSignal(0)
    let loadingState = createSignal(lsIdle)
    let steps = createSignal(newSeq[FlowStepEntry]())
    let events = createSignal(newSeq[FlowStepEvent]())
    let loops = createSignal(newSeq[FlowLoopInfo]())
    let focusedLoop = createSignal(-1)
    let windowRRTicks = createSignal(0)
    let styledLines = createSignal(newSeq[FlowStyledLine]())
    let diffSession = createSignal(false)
    let diffLoadingState = createSignal(lsIdle)
    let diffStyledLines = createSignal(newSeq[FlowStyledLine]())
    let diffSteps = createSignal(newSeq[FlowStepEntry]())

    # Derived: loading indicator.
    let isLoading = createMemo[bool] proc(): bool =
      loadingState.val == lsLoading

    # Derived: total iterations from the internal state.
    let totalIterations = createMemo[int] proc(): int =
      iterationCount.val

    let vm = FlowVM(
      store: store,
      flowMode: flowMode,
      selectedIteration: selectedIteration,
      hoveredStep: hoveredStep,
      showRawValues: showRawValues,
      iterationCount: iterationCount,
      loadingState: loadingState,
      steps: steps,
      events: events,
      loops: loops,
      focusedLoop: focusedLoop,
      windowRRTicks: windowRRTicks,
      layoutWindow: createSignal(FlowLayoutWindow(tabSize: 4)),
      layoutWindows: createSignal(newSeq[FlowLayoutWindow]()),
      windowReturns: createSignal(newSeq[FlowWindowReturn]()),
      windowPath: createSignal(""),
      windowFunction: createSignal(""),
      appliedWindows: 0,
      callRequests: FlowRequests(),
      diffRequests: FlowRequests(),
      styledLines: styledLines,
      diffSession: diffSession,
      diffLoadingState: diffLoadingState,
      diffStyledLines: diffStyledLines,
      diffSteps: diffSteps,
      isLoading: isLoading,
      totalIterations: totalIterations,
      disposeProc: dispose,
    )

    # `ct/load-flow` answers with a queued `ct/updated-flow` EVENT
    # (`src/db-backend/src/dap.rs`); its reply is an acknowledgement. A panel that
    # consumed only the reply would stay empty forever against the real
    # engine while every mock-driven test passed — the same event-path
    # hazard the transport adapter hit. Subscribe here, using the same
    # `data`-or-bare envelope convention `replay_data_store
    # .installBackendEventHandlers` uses.
    block installFlowEventHandler:
      let vmRef = vm
      store.backend.onEvent proc(event: JsonNode) =
        if event.isNil or event.kind != JObject or not event.hasKey("kind"):
          return
        let kind = event["kind"].getStr
        if kind != UpdatedFlowEventKind and kind != UpdatedFlowCommandName:
          return
        let payload =
          if event.hasKey("data"): event["data"]
          else: event
        vmRef.adoptFlowEvent(payload)

    # The window is loaded per stop by the session's stop loader
    # (`sdk/stop_loader`, pane `spFlow`), which calls `requestWindow`; this VM
    # holds and decodes it. The `ct/updated-flow` handler above adopts a
    # window whichever request it answers.

    vm

proc clearFlowWindow*(vm: FlowVM) =
  ## Reset the current flow window (e.g. across a `Ctrl+R` re-record) so
  ## editor watchers cannot re-adopt the previous recording's flow overlay.
  ## A request under way is not dropped: it may be the new recording's.
  if vm.isNil:
    return
  batch(proc() =
    vm.layoutWindow.val = FlowLayoutWindow(tabSize: 4)
    vm.layoutWindows.val = @[]
    vm.windowReturns.val = @[]
    vm.loops.val = @[]
    vm.focusedLoop.val = -1
    vm.steps.val = @[]
    vm.events.val = @[]
    vm.windowPath.val = ""
    vm.windowFunction.val = ""
    vm.styledLines.val = @[]
    vm.iterationCount.val = 0
    vm.loadingState.val = lsIdle)
