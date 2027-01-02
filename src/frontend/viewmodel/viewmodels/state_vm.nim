## viewmodels/state_vm.nim
##
## StateVM — ViewModel for the State (locals / globals / watches) panel.
##
## Holds reactive state for:
## - Which tab is active (locals, globals, watches)
## - Which variable paths are expanded in the tree view
## - Which path is selected (for keyboard navigation)
## - Watch expressions entered by the user
##
## Derives:
## - `currentVariables`: the variable list for the active tab
## - `isLoading`: whether the store is currently fetching data
##
## Runtime data loading is owned by this VM. The legacy StateComponent
## still mirrors backend responses into the shared store, but debugger
## moves in headless/app-VM sessions must be enough to request fresh locals
## without relying on component side effects.
##
## Degraded state (Page-Descriptions.md §14):
## - `degradedState`: resolved against `StatePaneDegradations`
## - `hasCodeState`: whether there is source for the current position —
##   moved here out of the view, where it was an inline length test
##
## Usage:
##   let vm = createStateVM(store)
##   vm.addWatch("total")
##   echo vm.currentVariables.val # locals, globals, then the watches

import std/[json, options, sets, tables, strutils]
import ./action_sink

import isonim/core/[signals, computation, owner, batch, async_compat]
from isonim/core/graph import OwnerBase
import isonim/services/async_value
import isonim/viewmodel

import ../backend/backend_service
import ../collab/[reducer, runtime_role, session_core, types]
import ../store/[replay_data_store, types as store_types]
from ../store/stop_timeline import stopIdentityOf
from ../store/locals_answer import variableFromValue, presentedValueText,
  LocalsAnswer
import ../viewport
export viewport
import origin_chain_types
import state_pane_keys
import ./nim_display

export state_pane_keys
import value_changes
# NOTE: deliberately does NOT import `common/types`. That module *includes*
# `common_types`, which is also included by `frontend/types.nim` under
# different `langstring`/`TableLike` bindings — so every type in it exists
# twice and the two copies are incompatible. Value-history rows therefore
# cross into this VM as `ValueHistoryRow` (see below), decoded from the wire
# JSON by `historyRowsOf` (or, in the VS Code extension, by `ui/state.nim`).

const
  WatchErrorType* = "watch error"
    ## The type name of a watch row the stop cannot answer: the engine's own
    ## refusal (`db-backend/src/watch_expression.rs` `refusal_type`) and the
    ## placeholder this VM draws for a watch the answer has no row for.
  WatchPendingType* = "watch pending"
    ## The type name of a watch row whose value has not arrived yet.

type
  VariableCategory* = enum
    ## PLAT-49 finding 12. WHICH GROUP A VARIABLE ROW BELONGS TO, as a value
    ## every front-end reads: every front-end lists the groups one after
    ## another in one list (Variable-State-Pane.md § Decisions, 2026-10-24), the
    ## terminal marks
    ## each ROW with its category (a one-letter tag, colour-coded) instead of
    ## spending a row on a separator per group. Declaration order is the order
    ## the groups are listed in.
    vcLocal = "local"
    vcArgument = "argument"
    vcGlobal = "global"
    vcReturnValue = "return value"
    vcRegister = "register"
    vcWatch = "watch"

  ValueHistoryRow* = object
    ## One row of a variable's value history, already reduced to the
    ## two fields the panel renders.
    ##
    ## Deliberately NOT the wire type
    ## ``common_types/language_features/value_history.nim::HistoryResult``.
    ## That type lives in an *included* module, so it exists twice with
    ## incompatible field types — once through ``common/types.nim``
    ## (``langstring = string``) and once through ``frontend/types.nim``
    ## (``langstring = cstring``). A ViewModel that named either copy
    ## would only be usable from one of the two worlds; the previous
    ## workaround was a generic ``updateHistory[T]`` with a
    ## ``cast[seq[HistoryResult]]``, which silently reinterpreted one
    ## layout as the other and was only ever sound because the JS
    ## backend erases the difference. Normalising at the host boundary
    ## (``ui/state.nim``) instead keeps this VM backend-neutral and
    ## natively compilable for the headless tests.
    locationTicks*: BiggestInt
      ## ``HistoryResult.location.rrTicks`` — the recording position the
      ## value was observed at.
    valueText*: string
      ## Rendered form of ``HistoryResult.value`` (``textRepr``).

  StateVM* = ref object of ViewModel
    ## Reactive state for the Variables pane (formerly the State pane).
    ##
    ## ONE LIST (Variable-State-Pane.md § Decisions, 2026-10-24): the locals,
    ## the globals when present, then the watched expressions — no tabs.
    ##
    ## Mutable signals:
    ##   expandedPaths   — set of variable paths whose children are visible
    ##   selectedPath    — path under the cursor (empty string = none)
    ##   watchExpressions — list of user-entered watch expressions
    ##
    ## Derived memos:
    ##   currentVariables — the pane's one list: locals, globals, watches
    ##   isLoading        — whether a locals request is in flight
    ##
    ## The store reference is kept for the auto-load effect.
    actionSink*: ActionSink
      ## Set in a mirror session: user actions go to the primary
      ## (`action_sink`); nil on a primary.
    store*: ReplayDataStore
    collabCore*: CollaborativeSessionCore
    runtimeRole*: ViewModelRuntimeRole

    # -- Mutable state --
    expandedPaths*: Signal[HashSet[string]]
    selectedPath*: Signal[string]
      ## Empty string means "no selection".
    watchExpressions*: Signal[seq[string]]
      ## THE SESSION'S watch list: every recording's StateVM of a session holds
      ## this same signal (`session_vm.ensureStateVM`), so a watch survives a
      ## process switch (Variable-State-Pane.md § Decisions, 2026-10-24).
    watchOrigins*: Signal[Table[string, string]]
      ## The recording each watch was added in, by expression (shared like
      ## `watchExpressions`). Empty for a watch added before any recording was
      ## known — such a watch belongs to every process.
    hideOtherProcessWatches*: Signal[bool]
      ## "Hide watches from other processes": when on, a watch added in another
      ## recording is left out of `currentVariables` while this one is shown.
      ## The reader's own setting; off by default.
    recordingId*: string
      ## The recording this StateVM shows (`ensureStateVM`); empty in a
      ## single-recording session.
    watchOwner*: StateVM
      ## The VM that edits the session's watch list for this one — the
      ## session's primary StateVM, set for every other recording's VM, so a
      ## watch added in any process goes through the one collaboration-backed
      ## owner. Nil on the owner itself.
    expandedHistories*: Signal[HashSet[string]]
    viewport*: Signal[Viewport]
      ## What the state pane was given (`setViewport`): it sizes the value
      ## budget the stop loader asks for (`localsCountBudgetFor`).
    loadingMore*: Signal[HashSet[string]]
      ## The row paths whose next elements are being fetched (`loadMore`) —
      ## what a view shows as busy on that row's "Load More". A signal, not
      ## derived from `elementLoads`, because a window that shows this
      ## session (`sync/synced_signals`) is told the rows and has no loads of
      ## its own; written only where a load starts, settles or is dropped.
    elementLoads: Table[string, AsyncValue[JsonNode]]
      ## The load of each row's next elements, by row path, asked at the stop
      ## shown now; all of them end when the debugger moves
      ## (`dropElementLoads`).
    owner: OwnerBase
      ## This ViewModel's reactive root, which owns `elementLoads`.
    valueHistory*: Signal[Table[string, seq[ValueHistoryRow]]]
      ## Value history per variable path. Keyed by the dot-separated
      ## variable path (``VariableViewState.path``) — the same key
      ## ``expandedHistories`` uses and the same key the
      ## ``ct/load-history`` request was sent under.

    # -- PLAT-51: changed values --
    valueChanges*: Signal[VariableDiff]
      ## WHAT THE STEP THAT PRODUCED THE CURRENT STOP CHANGED
      ## (`value_changes.diffAt`: against the recording's predecessor, not
      ## the stop the user came from). Every front-end draws a row whose path
      ## `isModified` in the shared changed-value style — the desktop's
      ## `.value-changed`, the terminal's and GPUI's same token (PLAT-51:
      ## Variable-State-Pane.md, "Changed-value styling"; no `[MOD]` badge).
    changeTimeline*: ValueTimeline
      ## The locals observed at each stop this session saw, the diff's input.
    originHops*: Signal[Table[string, seq[OriginHopRow]]]
      ## PLAT-51: the value-origin chains OPEN IN THE PANE, by the row's path,
      ## one row per hop — listed under the row as the desktop's in-row
      ## chain (`div.ct-origin-inline-chain`) is. A native host fills it
      ## (`loadValueOrigin` → `state_pane_keys.originHopRows`) when a row's
      ## origin badge or "Show value origin" opens it, and re-reads it at each
      ## stop. PLAT-70 Part E: each hop carries the tick `Enter` seeks to and
      ## its operands.
    selectedHop*: Signal[int]
      ## PLAT-70 Part E: the hop of `selectedPath`'s open chain that has the
      ## keyboard cursor, or -1 when the cursor is on the variable itself
      ## (`state_pane_keys.StateCursor`).
    openOperands*: Signal[HashSet[string]]
      ## PLAT-70 Part E: the hops whose operand snapshots are shown under
      ## them, keyed `operandKey(path, hop)`.

    # -- Derived state --
    currentVariables*: Memo[seq[store_types.Variable]]
    isLoading*: Memo[bool]
    codeStateLine*: Memo[string]
      ## Pre-formatted "<line> | <sourceCode>" string mirrored from
      ## the store. Empty when there is no source for the current
      ## position — the view renders the ``no-code`` fallback in that
      ## case so the ``#code-state-line-{id}`` element is always
      ## present in the DOM (Playwright tests rely on its presence).
    degradedState*: Memo[PaneDegradation]
      ## Page-Descriptions.md §14, resolved against
      ## `StatePaneDegradations`. `pdTraceTruncated` is the row this pane
      ## needs most: past the truncation point "no locals here" and "no
      ## locals were kept" are different answers, and only the second one
      ## is true.
    hasCodeState*: Memo[bool]
      ## Whether `codeStateLine` has content to render.
      ##
      ## This memo exists because the desktop view had the decision
      ## inline — `if vm.codeStateLine.val.len == 0: "code-state-line
      ## no-code"` in `views/isonim_state_view.nim` — which is precisely
      ## the "branch in a view" §14 forbids. The view now asks the
      ## ViewModel, and a second surface cannot answer it differently.
    onToggleHistory*: proc(expression: string)
      ## Optional bridge installed by StateComponent so the IsoNim
      ## value-history button can still enter the legacy history
      ## request pipeline.

    # -- Value Origin Tracking (M4, spec §3.2.1 + §3.2.3) --
    expandedOrigins*: Signal[HashSet[VariableId]]
      ## Per-row inline expansion state for the origin chain in the
      ## State Pane. The State Pane subscribes per row to decide
      ## whether to render the in-row hop chain. Mirrors the
      ## `OriginChainVM.expandedOrigins` signal so the legacy
      ## state-pane bridge can mutate either side without dragging
      ## the OriginChainVM into every component that already imports
      ## StateVM.
    breadcrumbStack*: Signal[seq[BreadcrumbEntry]]
      ## Breadcrumb navigation state (spec §3.3). Mirrored from
      ## `OriginChainVM.breadcrumbStack` for the same reason as
      ## `expandedOrigins` above.
    originSummaries*: Signal[Table[string, OriginSummary]]
      ## Per-row `originSummary` keyed by variable name. Populated
      ## from the `ct/load-locals` response per spec §3.2.3.
    originPreferences*: Signal[OriginPreferences]
      ## Per-pane mirror of the user-mutable origin badge / chain
      ## preferences (spec §3.7). Defaults to
      ## ``defaultOriginPreferences()``; the host bridges any updates
      ## from ``OriginChainVM.preferences`` into this signal so the
      ## State-Pane row renderer can pick the right badge variant
      ## without dragging the OriginChainVM into the State component.
    originMetadataMode*: Signal[string]
      ## M21 — active trace's origin-metadata mode label, surfaced by
      ## the State Pane settings sub-menu indicator ("Origin metadata:
      ## on / lazy / off / unavailable"). Bridged from the db-backend
      ## via the new ``ct/originMode`` DAP request; defaults to
      ## ``"unavailable"`` so the UI degrades cleanly when the backend
      ## hasn't responded yet (e.g. pre-launch).
    originChainLookup*: proc(name: string): Option[OriginChain]
      ## Optional bridge installed by the host (`state.nim`) so the
      ## per-row expanded chain (spec §3.2.1 collapsed → expanded) can
      ## look up the active chain for a variable. Returns ``none`` when
      ## no chain has been fetched yet — the row then renders the
      ## badge only and waits for the response.
    onShowOriginProc*: proc(expression: string; location: store_types.Location)
      ## Optional bridge invoked by `onShowOrigin` — installed by
      ## `origin_chain_bridges.wireOriginChainBridges` to forward into
      ## `OriginChainVM.onShowOrigin`, which sends the request; while it
      ## is installed `onShowOrigin` sends none of its own.
    onLoadOriginChainProc*: proc(expression: string;
                                 location: store_types.Location)
      ## Optional bridge the origin badge invokes when it expands a row
      ## whose chain `originChainLookup` does not hold (spec §3.2.1:
      ## "Clicking the badge (when loaded) expands the row in place to show
      ## the full hop chain"). It fetches the chain for the in-row block
      ## WITHOUT opening the side panel, which is the context menu's
      ## target (§3.1). Installed by
      ## `origin_chain_bridges.wireOriginChainBridges`.
    onContinueOriginChainProc*: proc(expression: string)
      ## Optional bridge for the in-row chain's "Continue tracing" (spec
      ## §5.3.1): walk the row's cut-off chain further, in place. Installed
      ## by `origin_chain_bridges.wireOriginChainBridges`.
    originChainContinuing*: proc(expression: string): bool
      ## Whether the row's chain is being continued now (reactive), so its
      ## button says so. Installed with `onContinueOriginChainProc`.
    onWatchesChangedProc*: proc(expressions: seq[string])
      ## Optional bridge invoked whenever the watch list changes, so the
      ## host can re-issue the locals request that carries them.
      ##
      ## THIS EXISTS BECAUSE THE TYPED EXPRESSION AND THE ANSWERED
      ## REQUEST WERE ON DIFFERENT OBJECTS. The watch input form calls
      ## `addWatch`, which updates this ViewModel; the request whose
      ## response the product actually renders is issued by the legacy
      ## `StateComponent.loadLocals`, which read `StateComponent.watch-
      ## Expressions` — a field only the call-site-less
      ## `submitWatchExpression` ever wrote. So a user could type a watch,
      ## watch it land in the ViewModel, and have it reach no request that
      ## anything listened to. The host installs this to close that gap.
      ## Nil on hosts (headless, storybook) that drive the request
      ## themselves.
    lastContextMenu*: Signal[seq[OriginContextMenuEntry]]
      ## Renderer-agnostic mirror of the most recently dispatched
      ## right-click context menu (M4 deliverable §3.1 "right-click
      ## context menu on State Pane variable rows"). The State Pane
      ## row's ``contextmenu`` handler populates this signal before
      ## the JS-only ``showContextMenu`` primitive is invoked so
      ## headless tests can inspect the menu items and exercise the
      ## "Show value origin" action proc without running a real DOM.
    crossProcessSwitchTargets*: proc(): seq[ProcessSwitchTarget]
      ## Optional bridge (spec §14.8: "The State Pane's right-click
      ## menu gains a 'Switch process' entry ... if a cross-process
      ## correlation is active"). Returns the sibling recordings the
      ## currently-active origin chain reaches, excluding the recording
      ## already being viewed. An empty result — the single-process
      ## case, or a session with no chain open — means no switch entry
      ## is offered at all, which is what "if a cross-process
      ## correlation is active" asks for.
    onSwitchProcessProc*: proc(recordingId: string)
      ## Optional bridge invoked by the "Switch process" menu entry.
      ## Installed by the host so the pivot goes through
      ## `SessionViewModel.onSwitchProcess` (which also re-points DAP
      ## request routing) rather than mutating anything here.

  ProcessSwitchTarget* = object
    ## One candidate of the §14.8 "Switch process" menu entry.
    recordingId*: string
    role*: string

  OriginContextMenuEntry* = object
    ## Renderer-agnostic context-menu item used by the State Pane
    ## row's right-click handler.  Mirrors the relevant fields of the
    ## JS-only ``ContextMenuItem`` (``frontend/types.nim``) so the
    ## Mock-side test can build + invoke menu items without depending
    ## on the legacy ``kdom.Event`` shape.  The JS-side row handler
    ## adapts each entry into a ``ContextMenuItem`` before passing the
    ## menu list to ``showContextMenu``.
    label*: string
      ## Visible menu-item label, e.g. ``"Show value origin"``.
    hint*: string
      ## Optional keyboard-shortcut hint shown right-aligned in the
      ## menu (matches the legacy ``ContextMenuItem.hint`` semantics).
    action*: proc()
      ## Action invoked when the user clicks the menu item.  For the
      ## "Show value origin" item this calls back into
      ## ``StateVM.onShowOrigin`` so the host bridge dispatches a
      ## ``ct/originChain`` request AND opens the side panel through
      ## the ``OriginChainVM`` (spec §3.1 + §3.2.2).

# ---------------------------------------------------------------------------
# Actions
# ---------------------------------------------------------------------------

const
  VariableCategoryTags*: array[VariableCategory, string] =
    ["L", "A", "G", "R", "X", "W"]
    ## The one-letter tag a row of each category carries where a front-end
    ## lists the categories together (the terminal): Local, Argument, Global,
    ## Return value, a register (X — R is taken by return values), Watch.

func categoryTag*(c: VariableCategory): string =
  VariableCategoryTags[c]


func stateEmptyText*(): string =
  ## What an empty Variables pane says, drawn by every front-end: nothing is
  ## in scope and nothing is watched yet — and where to type a watch.
  "No variables at this point of execution. Type an expression above to watch it."

func isInvalidWatch*(row: store_types.Variable): bool =
  ## A watch row the current stop cannot answer: the engine refused it, or
  ## the answer had no row for it. Shown as not valid here, never dropped.
  row.isWatch and row.typeName == WatchErrorType

func isPendingWatch*(row: store_types.Variable): bool =
  ## A watch row whose value has not arrived yet.
  row.isWatch and row.typeName == WatchPendingType

proc setHideOtherProcessWatches*(vm: StateVM; hide: bool) =
  ## Turn "Hide watches from other processes" on or off.
  if vm.isNil:
    return
  vm.hideOtherProcessWatches.val = hide

proc watchOrigin*(vm: StateVM; expression: string): string =
  ## The recording `expression` was added in, or "" when not recorded.
  if vm.isNil:
    return ""
  vm.watchOrigins.val.getOrDefault(expression, "")

proc noteWatchOrigin(vm: StateVM; expression, recordingId: string) =
  ## Record where a watch was added, unless it already has an origin.
  if recordingId.len == 0 or expression.len == 0:
    return
  let t = vm.watchOrigins.val
  if t.hasKey(expression):
    return
  var fresh = initTable[string, string]()
  for k, v in t:
    fresh[k] = v
  fresh[expression] = recordingId
  vm.watchOrigins.val = fresh

proc forgetWatchOrigin(vm: StateVM; expression: string) =
  let t = vm.watchOrigins.val
  if not t.hasKey(expression):
    return
  var fresh = initTable[string, string]()
  for k, v in t:
    if k != expression:
      fresh[k] = v
  vm.watchOrigins.val = fresh

proc toggleExpand*(vm: StateVM; path: string) =
  ## Toggle whether a variable path is expanded or collapsed.
  ## If the path is currently in the expanded set it is removed;
  ## otherwise it is added.
  if vm.actionSink.forwards("state", "toggleExpand", %*{"path": path}):
    return
  if not vm.collabCore.isNil:
    let expanded = not (path in vm.expandedPaths.val)
    let observedAddTags =
      if expanded: @[]
      else: vm.collabCore.liveAddTags(
        vm.collabCore.document.state.statePane.expandedPaths, path)
    discard vm.collabCore.dispatchLocalViewOp(
      vokToggleStatePath,
      "statePane.expandedPaths",
      %*{
        "path": path,
        "expanded": expanded,
        "observedAddTags": observedAddTags,
      },
    )
    return
  var paths = vm.expandedPaths.val
  if path in paths:
    paths.excl(path)
  else:
    paths.incl(path)
  vm.expandedPaths.val = paths

proc selectPath*(vm: StateVM; path: string) =
  ## Set the currently selected variable path.
  ## Pass an empty string to clear the selection.
  if vm.actionSink.forwards("state", "selectPath", %*{"path": path}):
    return
  if not vm.collabCore.isNil:
    discard vm.collabCore.dispatchLocalViewOp(
      vokSetRegister,
      "statePane.selectedPath",
      %*{"value": path},
    )
    return
  vm.selectedPath.val = path

proc isOriginWatch*(expression: string): bool =
  ## Value Origin Tracking (M4) — `origin(expr)` watch prefix per
  ## spec §3.1 "Watch expression with the prefix `origin(expr)`".
  ## The watch evaluator routes any matching expression through the
  ## `ct/originChain` path instead of `ct/load-locals`.
  let trimmed = expression.strip
  trimmed.startsWith("origin(") and trimmed.endsWith(")")

proc unwrapOriginWatch*(expression: string): string =
  ## Return the inner expression for an `origin(...)` watch. Returns
  ## the original string when the watch is not an origin watch.
  let trimmed = expression.strip
  if not isOriginWatch(trimmed):
    return expression
  trimmed[len("origin(") ..< trimmed.len - 1].strip

proc addWatch*(vm: StateVM; expression: string) =
  ## Add a watch expression. Duplicates are silently ignored.
  ## After adding, the auto-load effect will re-request locals with
  ## the updated watch list on the next rrTicks change.
  ##
  ## Value Origin Tracking (M4) — when `expression` is an
  ## `origin(...)` watch (spec §3.1), the addition is recorded
  ## verbatim so subsequent navigation through the trace re-evaluates
  ## the origin chain. The actual `ct/originChain` dispatch is wired
  ## via the host bridge so the `OriginChainVM` observes the same
  ## response and updates its `activeChain` signal.
  if vm.actionSink.forwards("state", "addWatch",
      %*{"expression": expression}):
    return
  if expression.len == 0:
    return
  # The session's watch list is edited by its owner; the watch remembers the
  # recording it was added in (Variable-State-Pane.md § Decisions).
  if not vm.watchOwner.isNil and vm.watchOwner != vm:
    vm.watchOwner.noteWatchOrigin(expression, vm.recordingId)
    vm.watchOwner.addWatch(expression)
    return
  vm.noteWatchOrigin(expression, vm.recordingId)
  if isOriginWatch(expression) and not vm.onShowOriginProc.isNil and
     not vm.store.isNil:
    let inner = unwrapOriginWatch(expression)
    if inner.len > 0:
      let loc = vm.store.debugger.val.location
      vm.onShowOriginProc(inner, loc)
  if not vm.collabCore.isNil:
    if vm.collabCore.liveWatchForExpression(expression).isSome:
      return
    let watchId = "watch:" & expression
    let orderKey = $vm.collabCore.document.state.statePane.visibleWatches.len
    discard vm.collabCore.dispatchLocalViewOp(
      vokAddWatch,
      "statePane.watchExpressions",
      %*{
        "watchId": watchId,
        "expression": expression,
        "orderKey": orderKey,
      },
    )
    return
  var exprs = vm.watchExpressions.val
  for existing in exprs:
    if existing == expression:
      return
  exprs.add(expression)
  vm.watchExpressions.val = exprs

proc removeWatch*(vm: StateVM; expression: string) =
  ## Remove a watch expression by value. No-op if not found.
  if vm.actionSink.forwards("state", "removeWatch",
      %*{"expression": expression}):
    return
  if not vm.watchOwner.isNil and vm.watchOwner != vm:
    vm.watchOwner.removeWatch(expression)
    return
  vm.forgetWatchOrigin(expression)
  if not vm.collabCore.isNil:
    let watch = vm.collabCore.liveWatchForExpression(expression)
    if watch.isNone:
      return
    discard vm.collabCore.dispatchLocalViewOp(
      vokRemoveWatch,
      "statePane.watchExpressions",
      %*{
        "watchId": watch.get.id,
        "observedAddTags": watch.get.addTags,
      },
    )
    return
  var exprs = vm.watchExpressions.val
  var idx = -1
  for i, e in exprs:
    if e == expression:
      idx = i
      break
  if idx >= 0:
    exprs.delete(idx)
    vm.watchExpressions.val = exprs

proc editWatch*(vm: StateVM; old, expression: string) =
  ## PLAT-51: EDIT a watch — `old` becomes `expression`, in its place in the
  ## list (Variable-State-Pane.md: watch expressions "add, edit, remove").
  ## No-op when `old` is not a watch; an edit to an expression already
  ## watched removes `old` (the list stays free of duplicates).
  if vm.actionSink.forwards("state", "editWatch",
      %*{"old": old, "expression": expression}):
    return
  if expression.len == 0 or old == expression:
    return
  if not vm.watchOwner.isNil and vm.watchOwner != vm:
    vm.watchOwner.editWatch(old, expression)
    return
  # An edited watch keeps the process it was added in.
  let origin = vm.watchOrigin(old)
  vm.forgetWatchOrigin(old)
  vm.noteWatchOrigin(expression, origin)
  if not vm.collabCore.isNil:
    vm.removeWatch(old)
    vm.addWatch(expression)
    return
  var exprs = vm.watchExpressions.val
  let at = exprs.find(old)
  if at < 0:
    return
  if expression in exprs:
    exprs.delete(at)
  else:
    exprs[at] = expression
  vm.watchExpressions.val = exprs

proc setViewport*(vm: StateVM; v: Viewport) =
  ## The size the state pane was given (Viewport-Driven-Loading V1); the
  ## stop loader's value budget follows it.
  # A mirror reports its measured size to the primary and keeps it too.
  discard vm.actionSink.forwards("viewport", "set", %*{
    "pane": "state", "rows": v.rows, "depth": v.cols,
    "firstRow": v.firstRow})
  vm.viewport.val = v

const
  LoadMoreCount* = LocalsMinCountLimit
    ## Elements one "Load More" adds while the state pane has not been
    ## measured — the locals request's per-collection floor, so a collection
    ## grows by the same step it was first cut to.

func loadMoreCountFor*(v: Viewport): int =
  ## Elements one "Load More" adds for a state pane showing `v`
  ## (Viewport-Driven-Loading V2, "Value children": the expanded node's
  ## visible region, never a fixed number): the rows the pane shows — the
  ## most of a node's new children that can be on screen at once — plus the
  ## `LeadRows` every windowed list fetches past its last visible row.
  ## `LoadMoreCount` for an unmeasured pane.
  if not v.measured: LoadMoreCount
  else: v.rows + LeadRows

proc variableAt(locals: seq[Variable]; path: string;
                indices: var seq[int]): Option[Variable] =
  ## The row named by `path` (child names joined with `.`, the local's name
  ## first — `VariableViewState.path`), and the element indices that reach it
  ## from the local, for `ct/load-value-elements`'s `path`.
  let parts = path.split('.')
  if parts.len == 0:
    return none(Variable)
  var current: Variable
  var found = false
  for v in locals:
    if v.name == parts[0]:
      current = v
      found = true
      break
  if not found:
    return none(Variable)
  for part in parts[1 .. ^1]:
    var at = -1
    for i, c in current.children:
      if c.name == part:
        at = i
        break
    if at < 0:
      return none(Variable)
    indices.add at
    current = current.children[at]
  some(current)

proc appendElements(v: var Variable; path: openArray[int];
                    added: seq[Variable]; more: bool) =
  ## Append `added` to the children of the row `path` reaches under `v`.
  if path.len == 0:
    v.children.add added
    v.moreElements = more
    if not more:
      v.elementsTotal = 0
    return
  appendElements(v.children[path[0]], path[1 .. ^1], added, more)

type
  ElementsAsk = object
    ## One `ct/load-value-elements` request: the question of a row's load.
    expression: string  ## the local the row belongs to
    path: seq[int]      ## the element indices from the local to the row
    start, count: int
    rrTicks: uint64

proc markLoadingMore(vm: StateVM; path: string; busy: bool) =
  var rows = vm.loadingMore.val
  if busy: rows.incl path
  else: rows.excl path
  vm.loadingMore.val = rows

proc dropElementLoads(vm: StateVM) =
  ## End every row's load: what it was asked about is no longer shown, and
  ## its answer, if it still comes, writes nothing.
  if vm.elementLoads.len == 0:
    return
  for load in vm.elementLoads.values:
    load.dispose()
  vm.elementLoads.clear()
  vm.loadingMore.val = initHashSet[string]()

proc addElements(vm: StateVM; path: string; resp: JsonNode) =
  ## Append the slice `resp` answers with to the row `path`.
  if not responseSucceeded(resp):
    return
  let store = vm.store
  let body = responseBody(resp)
  let first = body{"startIndex"}.getInt(-1)
  var current: seq[int] = @[]
  let now = variableAt(store.locals.locals.val, path, current)
  # The slice continues what the row holds NOW; anything else (a reload
  # in between) is not appended.
  if now.isNone or first != now.get.children.len:
    return
  let expression = path.split('.')[0]
  var added: seq[Variable] = @[]
  for i, e in body{"elements"}.getElems:
    added.add variableFromValue("[" & $(first + i) & "]", e)
  var locals = store.locals.locals.val
  for li in 0 ..< locals.len:
    if locals[li].name == expression:
      appendElements(locals[li], current, added,
                     body{"more"}.getBool(false))
      break
  store.locals.locals.val = locals

proc loadMore*(vm: StateVM; path: string) =
  ## "Load More" (UI-Data-Loading-Guidelines Pattern 3): the next
  ## `loadMoreCountFor(viewport)` elements of the collection at row `path`,
  ## which the locals budget cut short (`Variable.moreElements`), appended to
  ## its children. Asked once at a time per row; a load about a stop the
  ## debugger has since left is dropped. A row with nothing more does nothing.
  if vm.actionSink.forwards("state", "loadMore", %*{"path": path}):
    return
  let store = vm.store
  if store.isNil or path.len == 0 or path in vm.loadingMore.val:
    return
  var indices: seq[int] = @[]
  let row = variableAt(store.locals.locals.val, path, indices)
  if row.isNone or not row.get.moreElements:
    return
  let ask = ElementsAsk(
    expression: path.split('.')[0], path: indices,
    start: row.get.children.len, count: loadMoreCountFor(vm.viewport.val),
    rrTicks: store.debugger.val.rrTicks)
  if vm.elementLoads.hasKey(path):
    vm.elementLoads[path].dispose()   # the row's previous slice, settled
  vm.markLoadingMore(path, true)
  runWithOwner(vm.owner, proc() =
    vm.elementLoads[path] = createAsync(
      proc(): ElementsAsk = ask,
      proc(ask: ElementsAsk): PlatformFuture[JsonNode] =
        store.backend.send("ct/load-value-elements", %*{
          "expression": ask.expression, "path": ask.path,
          "startIndex": ask.start, "count": ask.count,
          "rrTicks": ask.rrTicks}),
      onSettled = proc(ask: ElementsAsk; outcome: Outcome[JsonNode]) =
        vm.markLoadingMore(path, false)
        if outcome.kind == OutcomeKind.answered:
          vm.addElements(path, outcome.value)))

proc continueOriginChain*(vm: StateVM; expression: string) =
  ## "Continue tracing" under the row `expression`'s cut-off chain (spec
  ## §5.3.1): walk it further, in place. A mirror's (a VS Code panel) is the
  ## primary's to run, over its connection to the replay.
  if vm.actionSink.forwards("state", "continueOriginChain",
      %*{"expression": expression}):
    return
  if not vm.onContinueOriginChainProc.isNil:
    vm.onContinueOriginChainProc(expression)

proc toggleHistory*(vm: StateVM; expression: string) =
  if vm.actionSink.forwards("state", "toggleHistory",
      %*{"expression": expression}):
    return
  # Build a fresh HashSet to avoid same-reference equality on the JS target.
  # See updateHistory for full explanation.
  var h = initHashSet[string]()
  for x in vm.expandedHistories.val:
    h.incl(x)
  if expression in h:
    h.excl(expression)
    vm.expandedHistories.val = h
  else:
    h.incl(expression)
    vm.expandedHistories.val = h
    if not vm.onToggleHistory.isNil and not vm.valueHistory.val.hasKey(expression):
      vm.onToggleHistory(expression)

proc updateHistory*(vm: StateVM; expression: string;
                    rows: seq[ValueHistoryRow]) =
  ## Store the value-history rows the backend returned for `expression`.
  ##
  ## `expression` MUST be the same key the request was made under — the
  ## variable's dot-separated `path` (see `VariableViewState.path`), which
  ## `toggleHistory` records in `expandedHistories` and which
  ## `state_view.flattenVariables` reads back. A mismatch here silently
  ## renders an empty history container.
  ##
  ## Creates a fresh table rather than mutating in-place: on the JS target,
  ## signals use reference equality (state.value == value), so mutating the
  ## existing table and writing it back suppresses the reactive notification.
  let oldH = vm.valueHistory.val
  var h = initTable[string, seq[ValueHistoryRow]]()
  for k in oldH.keys:
    h[k] = oldH[k]
  h[expression] = rows
  vm.valueHistory.val = h

proc historyRowsOf*(body: JsonNode): seq[ValueHistoryRow] =
  ## Decode the `body` of a `ct/load-history` answer
  ## (`{"results": [{"location": {"rrTicks"}, "value"}, …]}`) into the rows the
  ## pane shows, each value presented as the locals rows present theirs.
  if body.isNil or body.kind != JObject:
    return
  for r in body.getOrDefault("results").getElems:
    let value = r.getOrDefault("value")
    result.add ValueHistoryRow(
      locationTicks: r{"location", "rrTicks"}.getBiggestInt(0),
      valueText: (if value.isNil: "" else: presentedValueText(value)))

proc loadValueHistory*(vm: StateVM; expression: string) =
  ## Ask the engine for the history of `expression`'s value at the current
  ## stop (`ct/load-history`) and store the answer under the same key
  ## (`updateHistory`). A host installs it as `onToggleHistory`, so opening a
  ## row's history and the new-stop refresh both ask through it. A failed
  ## request leaves the history unanswered rather than empty: an empty history
  ## is an answer ("the value never changed") that the engine did not give.
  if vm.isNil or vm.store.isNil or vm.store.backend.isNil or
     expression.len == 0:
    return
  let dbg = vm.store.debugger.val
  let fut = vm.store.backend.send("ct/load-history", %*{
    "expression": expression,
    "location": {"path": dbg.location.file, "line": dbg.location.line,
                 "rrTicks": dbg.rrTicks},
    "isForward": false})
  let theVm = vm
  async_compat.onComplete(fut,
    proc(response: JsonNode) =
      if responseSucceeded(response):
        theVm.updateHistory(expression, historyRowsOf(responseBody(response))),
    proc(message: string) = discard)

# ---------------------------------------------------------------------------
# Value Origin Tracking (M4) actions — keep adjacent to `toggleHistory`
# because each variable row exposes both an "open history" and an
# "open origin" affordance per spec §3.2.1 / §3.2.3.
# ---------------------------------------------------------------------------

proc onShowOrigin*(vm: StateVM; expression: string; location: store_types.Location) =
  ## "Show value origin" for `expression` at `location`: one gesture puts
  ## exactly one `ct/originChain` request (spec §5.3) on the wire.
  ##
  ## When the host has installed `onShowOriginProc`
  ## (`origin_chain_bridges.wireOriginChainBridges`), the request is the
  ## OriginChainVM's to send: it owns the side panel, the breadcrumb and
  ## the request tracking that discards a superseded or cancelled answer.
  ## Sending here as well would make the backend walk the chain twice,
  ## each walk spending its own budget (§6.1.7), for an answer the VM
  ## discards. Only without that bridge — a StateVM with no OriginChainVM
  ## behind it — is the request sent from here.
  if vm.actionSink.forwards("state", "onShowOrigin",
      %*{"expression": expression, "location": sinkArg(location)}):
    return
  if not vm.onShowOriginProc.isNil:
    vm.onShowOriginProc(expression, location)
  elif not vm.store.isNil and not vm.store.backend.isNil:
    let args = originChainArgs(expression = expression)
    discard vm.store.backend.send("ct/originChain", args)

proc toggleOriginExpansion*(vm: StateVM; row: VariableId) =
  ## Toggle the in-row inline chain expansion for `row`. The State
  ## Pane subscribes per row and renders the chain when the row's id
  ## is present (spec §3.2.1 collapsed → expanded).
  var expanded = vm.expandedOrigins.val
  if row in expanded:
    expanded.excl(row)
  else:
    expanded.incl(row)
  vm.expandedOrigins.val = expanded

proc pushBreadcrumb*(vm: StateVM; entry: BreadcrumbEntry) =
  ## Push a breadcrumb entry — used by the right-click context menu
  ## that opens the chain in the dedicated side panel (spec §3.3).
  var stack = vm.breadcrumbStack.val
  stack.add(entry)
  vm.breadcrumbStack.val = stack

proc popBreadcrumb*(vm: StateVM): Option[BreadcrumbEntry] =
  var stack = vm.breadcrumbStack.val
  if stack.len == 0:
    return none(BreadcrumbEntry)
  let last = stack[^1]
  stack.setLen(stack.len - 1)
  vm.breadcrumbStack.val = stack
  some(last)

proc updateOriginSummaries*(vm: StateVM;
                            summaries: openArray[(string, OriginSummary)]) =
  ## Bulk-replace the per-row origin-summary table. Called by the
  ## legacy `registerLocals` bridge so the IsoNim view sees the same
  ## data the legacy DOM consumes via the `ct/load-locals` response.
  var t = initTable[string, OriginSummary]()
  for (name, summary) in summaries:
    t[name] = summary
  vm.originSummaries.val = t

proc upsertOriginSummary*(vm: StateVM; name: string; summary: OriginSummary) =
  ## Update a single entry — used when a `ct/originSummary`
  ## placeholder fill arrives.
  var t = vm.originSummaries.val
  t[name] = summary
  vm.originSummaries.val = t

proc originSummaryFor*(vm: StateVM; name: string): Option[OriginSummary] =
  ## Look up the per-row origin summary for ``name``. Returns
  ## ``none`` when no summary has arrived yet — the State-Pane row
  ## renderer skips the badge in that case. Also checks Nim-demangled keys
  ## so demangled runtime rows (e.g. ``peakDelta`` for ``peakDelta_1``) still
  ## find their origin summary.
  let t = vm.originSummaries.val
  if t.hasKey(name):
    return some(t[name])
  for k, v in t:
    if demangleNimVarName(k) == name:
      return some(v)
  none(OriginSummary)

proc updateOriginMetadataMode*(vm: StateVM; modeLabel: string) =
  ## M21 — update the origin-metadata mode indicator the State Pane
  ## settings sub-menu surfaces. Bridged from the
  ## ``ct/originMode`` DAP response in ``ui/state.nim``. The label is
  ## one of ``"on"`` / ``"lazy"`` / ``"off"`` / ``"unavailable"``
  ## (spec §3.7 + M21 deliverable #4).
  vm.originMetadataMode.val = modeLabel

proc originMetadataModeLabel*(vm: StateVM): string =
  ## Read accessor for the State Pane settings sub-menu indicator.
  ## Returns the literal label the backend supplied; falls back to
  ## ``"unavailable"`` when no response has arrived yet (the default
  ## set inside ``createStateVM``).
  vm.originMetadataMode.val

proc isOriginExpanded*(vm: StateVM; row: VariableId): bool =
  ## Convenience predicate used by the row renderer to decide whether
  ## to attach the in-row expanded chain block below the value cell.
  row in vm.expandedOrigins.val

# ---------------------------------------------------------------------------
# Factory
# ---------------------------------------------------------------------------

proc createStateVM*(store: ReplayDataStore;
                    collabCore: CollaborativeSessionCore = nil;
                    runtimeRole = vrrStandalone;
                    watchOwner: StateVM = nil;
                    recordingId = ""): StateVM =
  ## Create a StateVM inside a reactive root owned by `withViewModel`.
  ## The reactive root is disposed via `vm.dispose()`.
  ##
  ## Sets up:
  ## 1. Mutable signals with sensible defaults
  ## 2. Derived memos for `currentVariables` and `isLoading`
  ## 3. Optional bridge callbacks supplied by the legacy component
  withViewModel proc(dispose: proc()): StateVM =
    let expandedPaths = createSignal(initHashSet[string]())
    let selectedPath = createSignal("")
    # Another recording's VM of the same session shares the owner's watch
    # list and origins (Variable-State-Pane.md § Decisions, 2026-10-24).
    let watchExpressions =
      if watchOwner.isNil: createSignal(newSeq[string]())
      else: watchOwner.watchExpressions
    let watchOrigins =
      if watchOwner.isNil: createSignal(initTable[string, string]())
      else: watchOwner.watchOrigins
    let hideOtherProcessWatches =
      if watchOwner.isNil: createSignal(false)
      else: watchOwner.hideOtherProcessWatches
    let expandedHistories = createSignal(initHashSet[string]())
    let valueHistory = createSignal(initTable[string, seq[ValueHistoryRow]]())
    let viewport = createSignal(Viewport())
    let loadingMore = createSignal(initHashSet[string]())
    let expandedOrigins = createSignal(initHashSet[VariableId]())
    let breadcrumbStack = createSignal(newSeq[BreadcrumbEntry]())
    let originSummaries = createSignal(initTable[string, OriginSummary]())
    let originPreferences = createSignal(defaultOriginPreferences())
    let originMetadataMode = createSignal("unavailable")
    let lastContextMenu = createSignal(newSeq[OriginContextMenuEntry]())
    let valueChanges = createSignal(VariableDiff())
    let originHops = createSignal(initTable[string, seq[OriginHopRow]]())
    let selectedHop = createSignal(-1)
    let openOperands = createSignal(initHashSet[string]())

    # Derived: THE PANE'S ONE LIST (Variable-State-Pane.md § Decisions,
    # 2026-10-24): the locals, the globals when the backend reports any, then
    # one row per watched expression, in the session's watch order.
    #
    # A watch's row is the engine's answer for it (watch answers ride the
    # locals response, split into `store.locals.watches` by `value.isWatch`).
    # A watch the answer has no row for is still listed — "evaluating…" while
    # the request is in flight, "not available at this stop" once it settled —
    # because a watch is never dropped for not evaluating. With "Hide watches
    # from other processes" on, a watch added in another recording is left out.
    let currentVariables = createMemo[seq[store_types.Variable]] proc(): seq[store_types.Variable] =
      let locFile = store.debugger.val.location.file
      let rawLocals = store.locals.locals.val
      var hasNimMarker = false
      if locFile.len == 0:
        for row in rawLocals:
          if row.name in ["nimErr_", "FR_", "nimErrorFlag"] or
             row.name.startsWith("oldNimErrFin") or
             row.name.startsWith("colontmpD_") or
             isUnmistakableNimCType(row.typeName):
            hasNimMarker = true
            break
      let isNimFocused =
        (store.localsLanguage() == "nim" or isNimSourcePath(locFile) or hasNimMarker) and
        not isGeneratedCPath(locFile)

      # Native replay backends (ct-native-replay) prepend resolved watch
      # expressions to `locals` without setting `isWatch = true`. Split any
      # leading exact-matching watch rows out so they render cleanly as watch
      # rows instead of duplicating as locals + bogus "not available" errors.
      var answered = store.locals.watches.val
      var localStartIdx = 0
      if answered.len == 0 and watchExpressions.val.len > 0:
        var leadingWatches: seq[store_types.Variable] = @[]
        for expr in watchExpressions.val:
          if localStartIdx < rawLocals.len and rawLocals[localStartIdx].name == expr:
            var w = rawLocals[localStartIdx]
            w.isWatch = true
            leadingWatches.add w
            inc localStartIdx
          else:
            break
        if leadingWatches.len > 0:
          answered = leadingWatches

      result = @[]
      for idx in localStartIdx ..< rawLocals.len:
        let row = rawLocals[idx]
        if isNimFocused:
          if isNimCompilerTemp(row.name):
            continue
          result.add normalizeNimVariable(row)
        else:
          result.add row
      for g in store.locals.globals.val:
        if isNimFocused:
          if isNimCompilerTemp(g.name):
            continue
          result.add normalizeNimVariable(g)
        else:
          result.add g
      let hide = hideOtherProcessWatches.val
      let origins = watchOrigins.val
      let loading = store.locals.loadingState.val == lsLoading
      for expression in watchExpressions.val:
        let origin = origins.getOrDefault(expression, "")
        if hide and recordingId.len > 0 and origin.len > 0 and
           origin != recordingId:
          continue
        var found = false
        for row in answered:
          if row.name == expression:
            # A row is a watch because the user typed it, whatever flag the
            # answer carried.
            var watchRow = if isNimFocused: normalizeNimVariable(row) else: row
            watchRow.name = expression
            watchRow.isWatch = true
            result.add watchRow
            found = true
            break
        if not found:
          result.add store_types.Variable(
            name: expression,
            value: (if loading: "evaluating…" else: "not available at this stop"),
            typeName: (if loading: WatchPendingType else: WatchErrorType),
            isWatch: true)

    # Derived: loading indicator.
    let isLoading = createMemo[bool] proc(): bool =
      store.locals.loadingState.val == lsLoading

    # Derived: pre-formatted code-state-line text. The view uses the
    # presence of this string to decide between the populated and the
    # ``no-code`` fallback markup. Wrapped through a memo so any future
    # transformation (e.g. truncation or HTML escaping) has a single
    # site, and so the view's reactive reads observe a stable signal.
    let codeStateLine = createMemo[string] proc(): string =
      store.locals.codeStateLine.val

    let hasCodeState = createMemo[bool] proc(): bool =
      store.locals.codeStateLine.val.len > 0

    # Derived: the §14 degraded state this pane renders.
    let degradedState = createMemo[PaneDegradation] proc(): PaneDegradation =
      resolveDegradation(store.degradedSnapshot(), StatePaneDegradations)

    let vm = StateVM(
      store: store,
      collabCore: collabCore,
      runtimeRole: runtimeRole,
      expandedPaths: expandedPaths,
      expandedHistories: expandedHistories,
      valueHistory: valueHistory,
      viewport: viewport,
      loadingMore: loadingMore,
      selectedPath: selectedPath,
      watchExpressions: watchExpressions,
      watchOrigins: watchOrigins,
      hideOtherProcessWatches: hideOtherProcessWatches,
      recordingId: recordingId,
      watchOwner: watchOwner,
      currentVariables: currentVariables,
      isLoading: isLoading,
      codeStateLine: codeStateLine,
      hasCodeState: hasCodeState,
      degradedState: degradedState,
      expandedOrigins: expandedOrigins,
      breadcrumbStack: breadcrumbStack,
      originSummaries: originSummaries,
      originPreferences: originPreferences,
      originMetadataMode: originMetadataMode,
      lastContextMenu: lastContextMenu,
      valueChanges: valueChanges,
      originHops: originHops,
      selectedHop: selectedHop,
      openOperands: openOperands,
      changeTimeline: initValueTimeline(),
      disposeProc: dispose,
    )

    # THE STOP, not the whole `DebuggerState`. The auto-load below asks for
    # the values at a stop, and a write that changes only `status` — every
    # native step marks the debugger `dsStepping` at the stop it is LEAVING
    # before the new position arrives — is not a new stop. Subscribing to the
    # whole state re-ran the effect for it and sent a `ct/load-locals` about
    # the stop being left, whose answer can only ever be dropped.
    let stop = createMemo[string] proc(): string =
      stopIdentityOf(store.debugger.val)

    # A "Load More" is about the stop it was asked at: a move ends them all.
    vm.owner = getOwner()
    createEffect proc() =
      discard stop.val
      untrack(proc() = vm.dropElementLoads())

    # VALUE ORIGIN (spec §3.2.1): A ROW LEFT EXPANDED ACROSS A MOVE SHOWS ITS
    # CHAIN AT THE NEW STOP. The in-row block draws only a chain answered at
    # the current stop (`originChainLookup`), so after a move an expanded row
    # would otherwise sit open and empty until it was collapsed and expanded
    # again. The new stop's summaries arrive with its locals, after the move,
    # so this runs on both: each expanded row that has a loaded summary here
    # and no chain is asked once (`onLoadOriginChainProc` asks at most once
    # per row per stop). Placeholder rows are left to their own fill.
    #
    # Only where this process may issue backend commands, as the watch effect
    # below: a collaborator mirrors a session another process owns.
    # Iterating `expandedOrigins.val` walks a copy, so a request that answers
    # synchronously cannot disturb the walk.
    if mayIssueBackendCommands(runtimeRole):
      createEffect proc() =
        discard stop.val
        let summaries = originSummaries.val
        untrack(proc() =
          if vm.onLoadOriginChainProc.isNil:
            return
          let location = store.debugger.val.location
          for row in expandedOrigins.val:
            if not summaries.hasKey(row.name) or
                summaries[row.name].isPlaceholder:
              continue
            if not vm.originChainLookup.isNil and
                vm.originChainLookup(row.name).isSome:
              continue
            vm.onLoadOriginChainProc(row.name, location))

    # PLAT-51: THE CHANGED VALUES. Every answer for the locals is observed at
    # the stop it belongs to — an answer is admitted only while the debugger
    # is still at the stop it was requested at (PLAT-29), so the position read
    # when it lands is its stop — and the diff is taken there. A stop whose
    # locals have not arrived yet observes the previous answer at the new
    # tick; the real answer REPLACES that snapshot when it lands
    # (`ValueTimeline.observe` replaces a re-observed tick), so the marks
    # settle on the right rows.
    #
    # Derived only where the backend's facts originate. A collaborator — a
    # mirror of a session another process owns — receives `valueChanges` from
    # its owner with the locals, and deriving it again here would diff against
    # the stops THIS process happened to see: a batch that merges several moves
    # shows a mirror one stop where the owner saw three.
    if ownsBackend(runtimeRole):
      createEffect proc() =
        discard stop.val
        let locals = store.locals.locals.val
        untrack(proc() =
          let d = store.debugger.val
          if d.rrTicks == 0'u64 and locals.len == 0:
            return
          vm.changeTimeline.observe(d.rrTicks, snapshotOf(locals))
          vm.valueChanges.val = vm.changeTimeline.diffAt(d.rrTicks))

    createEffect proc() =
      discard stop.val
      let watches = watchExpressions.val
      if not mayIssueBackendCommands(runtimeRole):
        return
      # THE HOST BRIDGE FIRST. On the VS Code extension the request whose
      # response is rendered is issued by the legacy `StateComponent`, and
      # this is what tells it the watch list changed. Reading
      # `watchExpressions.val` above is what subscribes this effect to it,
      # so adding or removing a watch re-runs both lines.
      if not vm.onWatchesChangedProc.isNil:
        vm.onWatchesChangedProc(watches)
      # THE ONE `ct/load-locals` PER STOP on a host whose answers arrive
      # through the store's backend (the web renderer: `ui/state.nim` makes
      # the legacy component's own sender stand down once this store is the
      # session's). Its language is the stopped-in file's (`requestLocals`'
      # default, `ReplayDataStore.localsLanguage`). A host that fetches and
      # applies the locals itself (`localsLoadedByHost`) is not sent a second
      # request its decoder would never read.
      if store.localsLoadedByHost:
        return
      # Untracked: the request reads the position (its tick, its file's
      # language, the stop it is sent at), and those reads must not subscribe
      # this effect to the whole `DebuggerState` again.
      # The store decodes and applies the answer; the rows' origin summaries
      # (the origin badges) are this ViewModel's, so they are taken here.
      untrack(proc() =
        store.requestLocals(store.debugger.val.rrTicks,
                            watchExpressions = watches,
                            onApplied = proc(answer: LocalsAnswer) =
                              vm.updateOriginSummaries(answer.origins)))

    # A VALUE HISTORY IS ABOUT THE STOP IT WAS ASKED AT: the engine answers
    # with the history of the variable in the CALL the debugger is in. A
    # history cached under the expression alone and kept across moves showed
    # the previous call's history after a move to another call. So a new stop
    # drops every cached history, and each one the reader has open is asked
    # for again, at the new stop (UI-Data-Loading-Guidelines Pattern 5).
    var historyStop = ""
    var historyStopSeen = false
    createEffect proc() =
      let at = stop.val
      untrack(proc() =
        if not historyStopSeen:
          historyStopSeen = true
          historyStop = at
          return
        if at == historyStop:
          return
        historyStop = at
        if vm.valueHistory.val.len > 0:
          vm.valueHistory.val = initTable[string, seq[ValueHistoryRow]]()
        if not vm.onToggleHistory.isNil:
          for expression in vm.expandedHistories.val:
            vm.onToggleHistory(expression))

    vm

proc isChanged*(vm: StateVM; path: string): bool =
  ## PLAT-51: whether the row at `path` (the dot path `expandedPaths` uses)
  ## holds a value the step that produced the current stop changed — drawn
  ## in the shared changed-value style on every front-end.
  not vm.isNil and vm.valueChanges.val.isModified(path)

proc jumpToHistoryEntry*(vm: StateVM; ticks: int64) =
  ## PLAT-51: a value-history entry is a NAVIGATION ROW (Variable-State-Pane
  ## .md; Click-Navigation.md §2): go to the tick its value was recorded at
  ## (`ct/goto-ticks`, the seek the terminal's and GPUI's history rows send).
  if vm.actionSink.forwards("state", "jumpToHistoryEntry",
      %*{"ticks": ticks}):
    return
  if vm.isNil or vm.store.isNil or ticks < 0:
    return
  vm.store.requestHistoricalNavigation("ct/goto-ticks", %*{"ticks": ticks})
