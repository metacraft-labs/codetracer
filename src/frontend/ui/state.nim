import
  ui_imports,
  value,
  ../communication,
  ../event_helpers,
  ../../common/ct_event,
  ../viewmodel/viewmodels/origin_chain_types

from std / dom import nil # imports dom, without directly its items: you need to use `dom.Node`

# ---------------------------------------------------------------------------
# ViewModel layer — wired in parallel with the legacy event-bus code.
# The StateVM receives the same data but does not affect rendering yet.
# ---------------------------------------------------------------------------
import std/json
import ../viewmodel/views/field_keys
from ../viewmodel/backend/backend_service import BackendService, BackendFuture
from ../dap import DapApi, trackCtRequests, ctRequestIdOf, ctRequestSessionId
from ../lib/electron_presence import inElectron
import ./session_viewmodels
import ./presented_value
import ../viewmodel/store/replay_data_store
from ../viewmodel/store/types as store_types import nil
import ../viewmodel/viewmodels/state_vm
import ../viewmodel/viewmodels/origin_chain_vm
import ../viewmodel/viewmodels/origin_chain_types
import ../viewmodel/viewmodels/origin_chain_bridges as origin_chain_bridges
from ../viewmodel/viewmodels/scratchpad_vm import ScratchpadVM
import isonim/core/[signals, computation]
from isonim/core/owner import createRoot
from isonim/web/dom_api import nil
import ./panel_host
from ../viewmodel/session_vm import SessionViewModel
# Horizontal-Overflow.md §5: the State pane's values are table cells.
from ../viewmodel/views/isonim_state_view import attachStateTableOverflow
when defined(ctWasmPanes):
  import ./wasm_pane_split
from std/jsffi import JsObject
import isonim_origin_chain
import origin_chain_runtime

# The pane's StateVM: the SHOWN tab's session's (`initStateVMFromSession`,
# called again on every tab switch). The panel host renders each tab's State
# pane over its own tab's session (`ui/panel_host`), so these two name only
# what the window-level bridges (the watch input, the origin side panel) act
# on; what a session's moves and answers write goes to that session's own
# store (`syncStoreDebuggerPositionInto`, `wireLocalsAnswers`).
var stateVMInstance: StateVM
var stateVMStore: ReplayDataStore

when defined(js):
  proc setTimeoutWithArg[T](cb: proc(x: T) {.cdecl.}, delay: int, arg: T) {.importjs: "setTimeout(#, #, #)".}


# Value Origin Tracking (M4): a single module-level OriginChainVM
# instance is created alongside the StateVM so the State Pane's inline
# badge click handler can both expand the row AND dispatch the
# placeholder-resolve / chain-fetch request through the same VM the
# side-panel uses. The instance is kept module-local because the State
# Pane is the primary entry-point — other surfaces (scratchpad,
# editor) read from the same VM via the host bridges.
var originChainVMInstance: OriginChainVM

# let MIN_NAME_WIDTH: float = 15 #%
# let MAX_NAME_WIDTH: float = 85 #%
# let TOTAL_VALUE_COMPONENT_WIDTH: float = 95 #%

proc calculateValueWidth(self: StateComponent):float = self.totalValueWidth - self.nameWidth
func watchInputId(self: StateComponent): cstring =
  cstring(fmt"watch-{self.id}")

proc submitWatchExpression(self: StateComponent) =
  if self.stableBusy:
    return

  let selector = cstring(fmt"#{self.watchInputId()}")
  let input = jq(selector)

  if input.isNil or input.toJs.length.to(int) == 0:
    return

  let expression = input.toJs.value.to(cstring)

  if ($expression).find("\n") != NO_INDEX:
    self.api.errorMessage(cstring"newlines forbidden in watch expressions: not registered")
    return

  self.watchExpressions.add(expression)

  # Sync the new watch expression to the StateVM, whose stop loader re-asks
  # with it.
  # The watch belongs to this component's own tab (`ownPaneVM`).
  let ownVM = ownPaneVM(self, stateVMInstance, stateVM)
  if ownVM != nil:
    ownVM.addWatch($expression)

  input.toJs.value = cstring""


method restart*(self: StateComponent) =
  discard


# ---------------------------------------------------------------------------
# ViewModel bridge procs — sync legacy event data into the parallel store.
# Placed before onCompleteMove so they are visible at
# the call sites without forward declarations.
# ---------------------------------------------------------------------------

proc observePlaceholderBadges(container: dom_api.Element; vm: StateVM) =
  ## Value Origin Tracking (spec §3.2.3): hand each placeholder badge the pane
  ## shows to the lazy-fill observer (`origin_chain_runtime`), again whenever
  ## a new batch of locals — and so of placeholder tokens — arrives. Runs in
  ## the mount's reactive root.
  let panelContainer = container
  createEffect proc() =
    discard vm.originSummaries.val
    # After the rows for the new summaries are drawn.
    setTimeoutWithArg(proc(containerEl: dom_api.Element) {.cdecl.} =
      let nodeList = containerEl.toJs.querySelectorAll(
        cstring"button.ct-origin-badge.ct-origin-badge-placeholder")
      let count = nodeList.length.to(int)
      for i in 0 ..< count:
        observePlaceholderBadgeJs(nodeList[i])
    , 0, panelContainer)

setPanelDecorator(Content.State,
  proc(host: dom_api.Element; session: SessionViewModel) =
    observePlaceholderBadges(host, session.stateVM)
    # The WebAssembly core's pane is fitted and its details drawn by the
    # core host's decoration bundle (`web_core/web_core_decorations.nim`):
    # this module's copy attached to it as well, and the two took each
    # other's details away on every refresh.
    when defined(ctWasmPanes):
      if not drawnByWasmCore(Content.State):
        attachStateTableOverflow(cast[JsObject](host), session.stateVM)
    else:
      attachStateTableOverflow(cast[JsObject](host), session.stateVM))

# ---------------------------------------------------------------------------
# The Value origin pane (D-119, Nikolay, 2026-12-25).
#
# The side panel of `Value-Origin-Tracking.md` §3.1 / §3.2.2 is a pane of the
# layout, `Content.ValueOrigin`, like every other: it opens beside Variables
# (`utils.openLayoutTab`), docks, moves, resizes and closes as every pane
# does, and GoldenLayout draws its tab, its title and its ×.
#
# It used to be an `<aside>` appended to `document.body`, fixed to the
# window's right edge, with a tab and a × of its own drawn to look like a
# pane's (D-58), and the whole layout narrowed to make room for it. It was
# kept out of the layout to avoid a saved-layout migration, but a NEW
# `Content` ordinal needs none: no saved layout names it yet.
#
# Two things join the pane to the chain:
#   * the pane's renderer (below) draws `renderPanelDom` into the pane and
#     redraws it whenever the chain, the refusal or the breadcrumbs change;
#   * one effect per OriginChainVM opens the pane when the panel is asked
#     for (`sidePanelShown`), brings it forward when a new chain arrives, and
#     closes it when the chain is dismissed (Esc, §13.0). Closing the pane's
#     tab dismisses the chain (`ValueOriginComponent.unregister`), which also
#     clears the chain's marks in the editor (§8.1).
#
# The pane's element keeps the id and the `<aside>` the tests and the input
# stamps know it by (`#ct-origin-chain-side-panel`).
# ---------------------------------------------------------------------------

when defined(js):
  import std/dom as kdom_state
  import isonim/web/web_renderer
  var originSidePanelState = newOriginChainPanel()
  var originSidePanelEffectInstalled = false
  var originPaneWasShown = false
  var endOriginPaneEffect: proc()
    ## Ends the installed effect; nil when there is none.

  proc originPaneVM(session: SessionViewModel): OriginChainVM =
    ## The chain a pane over `session` shows: that session's, else the
    ## window's.
    if not session.isNil and not session.originChainVM.isNil:
      session.originChainVM
    else:
      originChainVMInstance

  proc originPaneKeyHandler(vm: OriginChainVM): proc(ev: kdom_state.Event) =
    ## ↑/↓/Enter/→/←/Esc per spec §13.0. Esc dismisses the chain, which
    ## closes the pane (`installOriginPaneEffect`).
    result = proc(ev: kdom_state.Event) =
      let keyEv = cast[kdom_state.KeyboardEvent](ev)
      let key = $keyEv.key
      if vm.isNil:
        return
      # Esc works without a chain too: while the question is asked, and on
      # the words that say why there is none.
      if fieldKeyOf(key) == fkCancel:
        dismissPanel(originSidePanelState)
        vm.closeSidePanel()
        return
      let chainOpt = vm.activeChain.val
      if chainOpt.isNone:
        return
      let chain = chainOpt.get
      case fieldKeyOf(key)
      of fkNext:
        focusNextHop(originSidePanelState, chain)
      of fkPrevious:
        focusPrevHop(originSidePanelState, chain)
      of fkCommit:
        enterHop(originSidePanelState, chain, vm)
      of fkRight:
        expandFocusedOperands(originSidePanelState, chain)
      of fkLeft:
        collapseFocusedOperands(originSidePanelState)
      else:
        return

  setPanelRenderer(Content.ValueOrigin,
    proc(r: WebRenderer; host: dom_api.Element;
         session: SessionViewModel): dom_api.Element =
      let vm = originPaneVM(session)
      let pane = kdom_state.document.createElement(cstring"aside")
      pane.setAttribute(cstring"id", cstring"ct-origin-chain-side-panel")
      pane.setAttribute(cstring"class", cstring"ct-origin-chain-side-panel")
      pane.setAttribute(cstring"aria-label", cstring"Value origin chain panel")
      pane.setAttribute(cstring"role", cstring"complementary")
      pane.setAttribute(cstring"tabindex", cstring"-1")
      if not vm.isNil:
        pane.addEventListener(cstring KeyDownEvent, originPaneKeyHandler(vm))
        # Redrawn whenever what it shows changes: the chain, the refusal that
        # stands in for one, the breadcrumbs (`renderPanelDom` reads them).
        # The effect belongs to the pane's mount and goes with it.
        createEffect proc() =
          discard vm.sidePanelShown()
          renderPanelDom(pane, vm, originSidePanelState, withTitle = false)
      cast[dom_api.Element](pane))

  proc valueOriginPaneItem(): GoldenContentItem =
    ## The Value origin pane's layout item, nil while it is not open.
    when defined(ctRenderer):
      if data.isNil or data.ui.isNil or data.ui.layout.isNil:
        return nil
      for _, comp in data.ui.componentMapping[Content.ValueOrigin]:
        if not comp.isNil and not comp.layoutItem.isNil and
           isAttachedToLayout(comp.layoutItem, data.ui.layout):
          return comp.layoutItem
    nil

  proc focusOriginPane() =
    let pane = kdom_state.document.getElementById(
      cstring"ct-origin-chain-side-panel")
    if not pane.isNil:
      try:
        pane.focus()
      except:
        discard

  proc openValueOriginPane() =
    ## Open the pane, or bring it forward in its stack if it is open.
    when defined(ctRenderer):
      if data.isNil or data.ui.isNil or data.ui.layout.isNil:
        return
      data.openLayoutTab(Content.ValueOrigin)
      focusOriginPane()

  proc closeValueOriginPane() =
    let item = valueOriginPaneItem()
    if not item.isNil:
      try:
        item.remove()
      except:
        discard

  proc installOriginPaneEffect() =
    ## The one effect that opens and closes the pane with the chain. Driven
    ## by an isonim effect over ``sidePanelShown`` (``sidePanelOpen``,
    ## ``activeChain``, ``refusal``). The layout is changed on the next turn,
    ## outside the reactive pass and whatever layout work triggered it.
    if originChainVMInstance.isNil:
      return
    if originSidePanelEffectInstalled:
      return
    originSidePanelEffectInstalled = true
    let vm = originChainVMInstance
    # In a root of its own, which `releaseOriginSidePanelEffect` ends: the
    # answers of a tab that is no longer shown open no pane here. A layout
    # change already waiting for its turn asks whether the tab still is.
    createRoot proc(endRoot: proc()) =
      endOriginPaneEffect = endRoot
      createEffect proc() =
        let shown = vm.sidePanelShown()
        # A new chain brings an open pane forward.
        discard vm.activeChain.val
        let wasShown = originPaneWasShown
        originPaneWasShown = shown
        if shown:
          discard kdom_state.window.setTimeout(proc() =
            if vm == originChainVMInstance and vm.sidePanelShown():
              openValueOriginPane(), 0)
        elif wasShown:
          discard kdom_state.window.setTimeout(proc() =
            if vm == originChainVMInstance and not vm.sidePanelShown():
              closeValueOriginPane(), 0)
        # The chain's marks in the code editor go with the chain (§8.1,
        # #1030): closing the pane (× or Esc) or asking a new question takes
        # them away, showing a chain brings its own. Redrawn on the next
        # turn, like the layout change.
        discard kdom_state.window.setTimeout(proc() =
          if vm == originChainVMInstance:
            setOriginHopMarks(vm.chainHopMarks()), 0)

  method unregister*(self: ValueOriginComponent) =
    ## The pane's tab was closed (or its layout torn down): the chain is
    ## dismissed with it, as Esc dismisses it, so the editor drops the chain's
    ## marks (§8.1) and the next "Show value origin" opens the pane again.
    if not originChainVMInstance.isNil:
      originChainVMInstance.closeSidePanel()
    procCall Component(self).unregister()

proc tryMountOriginSidePanel*() =
  ## Public entry-point invoked once the OriginChainVM is created.
  ## Idempotent — safe to call multiple times.
  when defined(js):
    installOriginPaneEffect()

proc releaseOriginSidePanelEffect*() =
  ## Forget the installed effect so the next ``tryMountOriginSidePanel``
  ## installs a fresh one.
  ##
  ## Needed because the effect captures its reactive dependencies from
  ## whichever ``OriginChainVM`` existed when it first ran. A new session
  ## *replaces* it in ``initStateVMFromSession``; without this reset the
  ## effect stays subscribed to the discarded VM's
  ## ``sidePanelOpen`` / ``activeChain`` signals, so the real VM's
  ## chain arrives and the pane never opens.
  when defined(js):
    if not endOriginPaneEffect.isNil:
      endOriginPaneEffect()
      endOriginPaneEffect = nil
    originSidePanelEffectInstalled = false
    originPaneWasShown = false
    # With no tab's panel after this one (its setup failed), no chain is
    # shown and the editors mark none. On the next turn, as the effect does.
    discard kdom_state.window.setTimeout(proc() =
      if originChainVMInstance.isNil: setOriginHopMarks(@[]), 0)

var scratchpadForPins: proc(): ScratchpadVM
  ## Where "Pin to scratchpad" puts a chain: the Scratchpad pane's
  ## ViewModel, resolved when the pin happens. `ui/scratchpad.nim` imports
  ## this module, so this module cannot import it back; it installs the
  ## resolver instead (`installScratchpadForPins`). Resolving at pin time
  ## rather than at wiring time is what lets the OriginChainVM be built
  ## before the Scratchpad pane's VM is, and follow that VM when it is
  ## replaced by the session's.

proc installScratchpadForPins*(resolve: proc(): ScratchpadVM) =
  scratchpadForPins = resolve

proc wireOriginChainBridges(stateVM: StateVM; originVM: OriginChainVM) =
  ## The production wiring of the origin badge, the side panel and the
  ## Scratchpad. It lives in the ViewModel layer
  ## (`origin_chain_bridges.wireOriginChainBridges`) so the headless
  ## suites drive the same bridges this renderer installs.
  origin_chain_bridges.wireOriginChainBridges(stateVM, originVM,
    proc(): ScratchpadVM =
      if scratchpadForPins.isNil: nil else: scratchpadForPins())

proc activeStateVM*(): StateVM =
  ## M42 §14.8 — expose the module-local `StateVM` so the bootstrap
  ## code path (`ui_js.nim`) can install the multi-process bridges the
  ## "Switch process" context-menu entry needs. Returns ``nil`` until
  ## the VM has been created.
  stateVMInstance

proc activeOriginChainVM*(): OriginChainVM =
  ## M29 §14.8 — expose the module-local `OriginChainVM` so the
  ## bootstrap code path (`ui_js.nim`) can attach it to the active
  ## `SessionViewModel` after `initStateVMFromSession` finishes.
  ## Returns ``nil`` until the VM has been created.
  originChainVMInstance

proc installSourceLanguage*(store: ReplayDataStore) =
  ## THE LANGUAGE the store's `ct/load-locals` names: the stopped-in file's,
  ## resolved from the file's name (`toLangFromFilename`).
  ## The host installs it before the session's ViewModels exist, because the
  ## stop loader may ask at once.
  store.sourceLanguageOf = proc(file: string): string =
    langWireName(toLangFromFilename(cstring(file)))

proc createSessionOriginChainVM*(vm: StateVM;
                                 scratchpad: ScratchpadVM = nil): OriginChainVM =
  ## The OriginChainVM of the session whose `StateVM` is `vm`, built once
  ## when that session's ViewModels are (`ui_js.configureSessionMiddleware`),
  ## with the bridges that let the State pane's row renderer dispatch
  ## ``ct/originChain`` requests through the same VM the side panel uses (M4
  ## deliverable §3.2.1 + §3.2.3). Each tab's session has its own, so a chain
  ## asked for in one tab is never shown in another.
  ##
  ## `scratchpad` is THAT session's Scratchpad ViewModel: a chain pinned from
  ## this session's side panel lands in this session's Scratchpad. Nil pins
  ## into the pane's (`installScratchpadForPins`), for a host with one
  ## session.
  result = createOriginChainVM(vm.store)
  if scratchpad.isNil:
    wireOriginChainBridges(vm, result)
  else:
    let target = scratchpad
    origin_chain_bridges.wireOriginChainBridges(vm, result,
      proc(): ScratchpadVM = target)

proc connectOriginEngine*(vm: OriginChainVM; dapApi: DapApi;
                          desktop = inElectron) =
  ## Let `vm` ask only when there is an engine behind `dapApi`, its session's
  ## connection. That is a desktop question: the desktop's main process drops
  ## the requests of a tab with no replay (`index/ipc_subsystems/dap`). A page
  ## in a browser may run its engine itself (`ui/web_replay_host`) and is
  ## never told of a replay, so there `hasReplay` says nothing, and the page
  ## always asks.
  if vm.isNil:
    return
  vm.hasEngine =
    if desktop: (proc(): bool = dapApi.hasReplay)
    else: nil

proc initStateVMFromSession*(vm: StateVM; originChain: OriginChainVM = nil) =
  ## Hand the pane the session's `StateVM` — the one
  ## `initializePanelViewModels` built on the session's store, so every
  ## reader of the session sees the same instance (Shared-DOM-Front-Ends D1).
  ## Called for the shown tab's session on every tab switch.
  ##
  ## `originChain` is that session's OriginChainVM
  ## (`createSessionOriginChainVM`); nil builds one here, for a host that keeps
  ## a single session.
  # First, so that a setup that fails leaves no other tab's panel to ask
  # (`showValueOriginOrSay` then says that there is none).
  originChainVMInstance = nil
  setOriginChainVM(nil)
  releaseOriginSidePanelEffect()
  let store = vm.store
  stateVMStore = store
  stateVMInstance = vm
  # The session's stop loader is the ONE sender of `ct/load-locals`.
  # A row's value history is asked for and applied by the ViewModel
  # (`ct/load-history` at the current stop), as on every front-end.
  let theVm = vm
  stateVMInstance.onToggleHistory = proc(expression: string) =
    theVm.loadValueHistory(expression)
  # The watch list needs no bridge here: the stop loader re-asks
  # `ct/load-locals` when it changes.
  # The companion OriginChainVM, its bridges wired so the State Pane row
  # renderer can dispatch ``ct/originChain`` requests through the same VM the
  # side-panel uses (M4 deliverable §3.2.1 + §3.2.3).
  originChainVMInstance =
    if originChain.isNil: createSessionOriginChainVM(vm)
    else: originChain
  # Publish the VM through the shared runtime so other surfaces
  # (history popover in ``ui/value.nim``, omniscience-flow overlay in
  # ``ui/flow.nim``, scratchpad chain cards) can enqueue placeholder
  # tokens into the same lazy-fill batch (spec §3.2.3).
  setOriginChainVM(originChainVMInstance)
  tryMountOriginSidePanel()
  cdebug "[PIPELINE] initStateVMFromSession: storeId=" & $store.storeId
  clog "StateVM: the session's instance installed"


proc valueDisplayText*(v: Value): string =
  ## What the State pane's value cell says a recorded value IS.
  ##
  ## PLAT-2: ONE CALL, TO THE ONE PRESENTER, AT THIS SURFACE'S DECLARED BUDGET.
  ##
  ## What it replaced was a three-way choice this pane made for itself, and the
  ## history is worth keeping because each arm was a real defect:
  ##
  ##   * it was `$v` — `text_representation.text`, a multi-line diagnostic DUMP.
  ##     A recorded sequence arrived intact and was displayed as the prose
  ##     `"Sequence(Seq [Field; 4]):\n  100\n  2000\n…"` inside the single
  ##     `span.value-expanded-text` the IsoNim view gives the value cell — while
  ##     the caret beside it already offered the real children.
  ##   * `$v` also LOST REFUSALS: `text()` has no `of Error` branch, so a watch
  ##     refusal — whose `msg` IS the explanation — reached the user as the four
  ##     characters `Error`.
  ##   * the fix was `textRepr` with a `$v` FALLBACK, because `textReprDefault`'s
  ##     `case` ends in `else: ""` and `Enum16`, `Enum32`, `Literal`, `Slice` and
  ##     `Any` fell through it into an EMPTY CELL. So the pane carried a
  ##     two-formatter ladder to work around a hole in one of them.
  ##
  ## The presenter is total — every `PValue` kind renders to something, and
  ## `value_presentation_test` asserts exactly that over the whole enum — so
  ## there is no hole to work around and no ladder. `Error` renders
  ## `<error: msg>` here and on all five other surfaces.
  if v.isNil:
    return ""
  statePanelValue(v).root.text

from ../viewmodel/viewmodels/nim_display import isUnmistakableNimCType, mapNimDisplayType

proc valueDisplayType*(v: Value): string =
  ## Original-language type name (``i32``, ``int``, ``string`` …)
  ## matching the legacy ``span.value-type`` text. The legacy value
  ## renderer used ``value.typ.langType`` directly for atom rows;
  ## fall back to the ``TypeKind`` enum string when the type metadata
  ## is missing so something useful still shows up in the view.
  if v.isNil:
    return ""
  if not v.typ.isNil and v.typ.langType.len > 0:
    let raw = $v.typ.langType
    if isUnmistakableNimCType(raw):
      return mapNimDisplayType(raw)
    return raw
  $v.kind

proc toVariableChildren*(val: Value): seq[store_types.Variable] =
  result = @[]
  if val.isNil:
    return

  var value = val
  if value.kind in {TypeKind.Pointer, TypeKind.Ref} and not value.refValue.isNil:
    value = value.refValue

  case value.kind:
  of Seq, Set, HashSet, OrderedSet, Array, Varargs:
    for i, element in value.elements:
      let childName = "[" & $i & "]"
      let hasChild = (if element.isNil: false else: element.elements.len > 0 or element.kind in {TypeKind.Pointer, TypeKind.Ref} or element.kind in {TypeKind.Instance, TypeKind.Union, TypeKind.Tuple, TypeKind.TableKind, TypeKind.Variant})
      result.add(makeVariable(
        name = childName,
        value = valueDisplayText(element),
        typeName = valueDisplayType(element),
        hasChildren = hasChild,
        children = toVariableChildren(element)
      ))
  of Variant:
    if not value.activeVariantValue.isNil:
      result = toVariableChildren(value.activeVariantValue)
  of TableKind:
    for items in value.items:
      let childName = $items[0]
      let element = items[1]
      let hasChild = (if element.isNil: false else: element.elements.len > 0 or element.kind in {TypeKind.Pointer, TypeKind.Ref} or element.kind in {TypeKind.Instance, TypeKind.Union, TypeKind.Tuple, TypeKind.TableKind, TypeKind.Variant})
      result.add(makeVariable(
        name = childName,
        value = valueDisplayText(element),
        typeName = valueDisplayType(element),
        hasChildren = hasChild,
        children = toVariableChildren(element)
      ))
  of Instance, Union, Tuple:
    if value.kind == Union:
      if not value.activeVariantValue.isNil:
        result = toVariableChildren(value.activeVariantValue)
    else:
      for i, label in value.typ.labels:
        if i < value.elements.len:
          let element = value.elements[i]
          let childName = $label
          let hasChild = (if element.isNil: false else: element.elements.len > 0 or element.kind in {TypeKind.Pointer, TypeKind.Ref} or element.kind in {TypeKind.Instance, TypeKind.Union, TypeKind.Tuple, TypeKind.TableKind, TypeKind.Variant})
          result.add(makeVariable(
            name = childName,
            value = valueDisplayText(element),
            typeName = valueDisplayType(element),
            hasChildren = hasChild,
            children = toVariableChildren(element)
          ))
  else:
    discard

proc localsToStoreRows*(legacyLocals: seq[Variable]): seq[store_types.Variable] =
  ## Map one ``ct/load-locals`` response body onto the store's rows.
  ##
  ## SEPARATED FROM ``syncStoreLocalsInto`` SO A TEST CAN CALL IT. The sync
  ## proc needs a session's store, which only exists once the app has
  ## booted, so every probe that wanted to know what the State
  ## pane *displays* had to re-implement this mapping by hand — and a
  ## hand-written copy cannot notice when the real one is wrong. It did not
  ## notice: `ci/test/watch_expressions_browser_probe.nim` read the refusal
  ## straight out of the wire's ``msg`` field and painted it, while the
  ## product's own mapping turned that same row into the bare word
  ## "Error" (``text_representation.text`` has no ``of Error`` branch, so
  ## ``$value`` fell through to ``$value.kind``). Twenty-four green checks
  ## over a pane that shipped the wrong string.
  ##
  ## So: one mapping, exported, and the probes call it.
  result = newVariableSeq()
  for v in legacyLocals:
    let hasChild = (if v.value.isNil: false else: v.value.elements.len > 0 or v.value.kind in {TypeKind.Pointer, TypeKind.Ref} or v.value.kind in {TypeKind.Instance, TypeKind.Union, TypeKind.Tuple, TypeKind.TableKind, TypeKind.Variant})
    result.add(makeVariable(
      name = $v.expression,
      value = valueDisplayText(v.value),
      typeName = valueDisplayType(v.value),
      hasChildren = hasChild,
      children = toVariableChildren(v.value),
      isWatch = (not v.value.isNil and v.value.isWatch),
    ))

proc syncStoreLocalsInto*(store: ReplayDataStore;
                          response: CtLoadLocalsResponseBody) =
  ## Mirror one `ct/load-locals` answer into `store` — the store of the
  ## session whose request it answers — so its StateVM's currentVariables
  ## memo sees the same data.
  ##
  ## Both RR and Materialized (DB) traces flow through this path;
  ## the only difference is *which* values arrive, not how the sync
  ## happens. Earlier versions of this proc read ``v.value.text`` as
  ## the rendered text — that field is only populated for Strings, so
  ## DB traces (whose primitives expose ``value.i`` / ``value.f`` /
  ## ``value.b``) reached the IsoNim view as empty rows.  The
  ## ``valueDisplayText`` helper now mirrors the legacy atom-value
  ## ``$value`` call which dispatches into the
  ## proper field per ``TypeKind``.
  if store.isNil or response.isNil:
    return
  # THE SESSION'S STOP LOADER APPLIES THE ANSWER IT ASKED FOR, through the
  # shared decoder (`store/locals_answer`), on the request's own future. This
  # fan-out delivers the same answer a second time; applying it here as well
  # would write the locals twice per stop.
  if store.localsLoadedByHost:
    return
  # WATCH ANSWERS TRAVEL IN THE SAME LIST. Each row carries `value.isWatch`
  # (set by the backend — see `db-backend/src/watch_expression.rs`); the
  # split itself belongs to `applyLocalsResponse`, which is the one place
  # every host performs it.
  let vmRows = localsToStoreRows(response.locals)
  # PLAT-29: THE ANSWER IS RECONCILED AGAINST THE STOP ITS OWN REQUEST WAS
  # SENT AT. `wireLocalsAnswers` recorded that stop under the request's
  # identity as the request was written — whichever of the web's two senders
  # wrote it — and `dap.deliverDapResponse` stamped the same identity into
  # this body. Matching by identity, not by order, is what keeps a second
  # sender or a second subscriber from pairing an answer with the wrong
  # request. One the debugger has moved past is dropped rather than drawn
  # beside the new stop.
  if not store.applyLocalsAnswer(vmRows,
                                 $ctRequestIdOf(response.toJs)):
    cdebug "[PIPELINE] syncStoreLocals: dropped an answer for a stop the " &
      "debugger has left"
    return
  cdebug fmt"[PIPELINE] syncStoreLocals: synced {vmRows.len} row(s) into store"

var localsRequestsTracked = false

proc localsStoreForRequest(requestId: cstring): ReplayDataStore =
  ## The store of the tab whose `DapApi` sent `requestId` (`dap.ctRequestId`
  ## names each request by its session), or the shown tab's when no open tab
  ## sent it.
  let vm = sessionVMOf(
    data.sessionWithDapSessionId(ctRequestSessionId(requestId)))
  if not vm.isNil: vm.store else: stateVMStore

proc wireLocalsAnswers*(viewsApi: MediatorWithSubscribers;
                        store: ReplayDataStore) =
  ## Connect the web renderer's `ct/load-locals` traffic to the store's
  ## request ledger — both ends, and the one direct subscription.
  ##
  ## THE WEB SENDS `ct/load-locals` FROM ONE PLACE PER STOP: the session's
  ## stop loader (`sdk/stop_loader` -> the real backend's `sendCommand` ->
  ## `DapApi.asyncSendCtRequest`), which also applies the answer, so
  ## `syncStoreLocalsInto` stands down on such a store. Every sender reaches `dap.dispatchCtRequest`, and that
  ## is where the tracker records each request's stop under its identity —
  ## so the matching holds however many senders there are. The answer reaches
  ## the store through the direct subscription below, where the mediator
  ## delivers it; the ledger answers any second
  ## delivery with the first verdict, and the entry is retired once
  ## `dap.deliverDapResponse`'s fan-out is over. (Measured under the real
  ## mediator constructors — `locals_answer_identity_test.nim` — the direct
  ## subscription is NOT reached: `viewsApi.emit` fans out to subscribed
  ## component mediators, and the root's own handlers run only for events a
  ## component sends up. It is kept, as it was in `ui_js.nim`, and the
  ## matching does not depend on how many deliveries there are.)
  ##
  ##
  ## PER SESSION: each tab's session calls this once with its own views
  ## mediator and store (`ui_js.configureSessionMiddleware`), so an answer
  ## reaches the store of the tab that asked, shown or not. The request
  ## tracking is the transport's, one for every tab, and finds each
  ## request's store by the session its identity names.
  if not localsRequestsTracked:
    localsRequestsTracked = true
    trackCtRequests(CtLoadLocals,
      onSent = proc(requestId: cstring) =
        let target = localsStoreForRequest(requestId)
        if not target.isNil:
          target.noteLocalsRequestSent($requestId),
      onAnswered = proc(requestId: cstring) =
        let target = localsStoreForRequest(requestId)
        if not target.isNil:
          target.forgetLocalsRequest($requestId))
  # A DIRECT viewsApi subscription, bypassing the component mediator routing,
  # so the store receives the answer even when the State component's own
  # subscription is not wired up yet.
  let sessionStore = store
  viewsApi.subscribe(CtLoadLocalsResponse,
    proc(kind: CtEventKind, response: CtLoadLocalsResponseBody, sub: Subscriber) =
      cdebug ("[PIPELINE] viewsApi.CtLoadLocalsResponse: received " &
        $(if response.isNil: 0 else: response.locals.len) & " variables")
      syncStoreLocalsInto(sessionStore, response))

proc lookupSourceLine(editors: JsAssoc[cstring, EditorViewComponent];
                      path: cstring; line: int): string =
  ## Look up the source code at `<path>:<line>` from the editor cache.
  ## Mirrors the legacy ``StateComponent.excerpt`` lookup which read
  ## ``data.ui.editors[path].tabInfo.sourceLines[line - 1]``. Returns
  ## an empty string when:
  ##   * the editor for this file has not been opened / its source
  ##     lines have not yet been populated, or
  ##   * the requested line is outside the source-lines bounds (1-based
  ##     line numbers, so ``line < 1`` or ``line > sourceLines.len``).
  ## In either case the caller (``syncStoreCodeStateLineInto``) routes the
  ## empty string into the IsoNim view's ``no-code`` fallback so the
  ## ``#code-state-line-{id}`` element is still emitted.
  ##
  ## `editors` are one tab's: the tab whose session stopped there.
  if line < 1 or editors.isNil:
    return ""
  let tab = editorTabPath(path, ViewSource) # the name the stop's file has as a tab
  if not editors.hasKey(tab):
    return ""
  let editor = editors[tab]
  if editor.isNil or editor.tabInfo.isNil:
    return ""
  let lines = editor.tabInfo.sourceLines
  if line > lines.len:
    return ""
  $lines[line - 1]

type
  SourceLineRetryData = ref object
    store: ReplayDataStore
    editors: JsAssoc[cstring, EditorViewComponent]
    path: cstring
    line: int
    attempts: int

proc retrySourceLine(data: SourceLineRetryData) {.cdecl.} =
  if data.store.isNil:
    return
  data.attempts += 1
  let cur = lookupSourceLine(data.editors, data.path, data.line)
  if cur.len > 0:
    data.store.updateCodeStateLine(data.line, cur)
    return
  if data.attempts < 30:
    setTimeoutWithArg(retrySourceLine, 100, data)

proc syncStoreCodeStateLineInto*(store: ReplayDataStore;
                                 editors: JsAssoc[cstring, EditorViewComponent];
                                 path: cstring; line: int) =
  ## Mirror the active source line into the ViewModel store so the
  ## IsoNim state view can render the ``#code-state-line-{id}``
  ## element. The lookup uses the in-memory editor cache populated as
  ## the user opens files; that cache is shared with the legacy
  ## ``StateComponent.excerpt`` proc.  Pushed unconditionally on every
  ## move event — DB-trace traces (where rrTicks is always 0) need
  ## this signal to flip from "no source" to "populated" when the
  ## editor finishes loading, just like RR traces.
  ##
  ## When the editor for ``path`` has not yet loaded its source lines
  ## (a typical race on the very first CtCompleteMove of a session),
  ## we schedule short retries so the populated text shows up as soon
  ## as the source arrives.  The retries stop once source is found or
  ## after a small budget — the caller will hit this proc again on
  ## the next move event.
  ##
  ## `store` and `editors` are ONE session's — the session the move belongs
  ## to, shown or not: its source line is looked up in its own tab's editors.
  if store.isNil:
    return
  let initial = lookupSourceLine(editors, path, line)
  store.updateCodeStateLine(line, initial)
  if initial.len > 0:
    return

  # Re-poll every 100 ms for up to ~3 s. The editor's source-lines
  # field is populated synchronously when the file content arrives
  # (see frontend/utils.nim ~line 1160 and renderer.nim
  # ``onTabReloaded``); the IsoNim view stays on the ``no-code``
  # fallback until then. The captured ``path`` / ``line`` are stable
  # for the duration of this scheduled re-check; any subsequent move
  # cancels the relevance of older retries because the next call to
  # ``syncStoreCodeStateLineInto`` overwrites the signal anyway.
  let retryData = SourceLineRetryData(
    store: store,
    editors: editors,
    path: path,
    line: line,
    attempts: 0
  )
  setTimeoutWithArg(retrySourceLine, 100, retryData)

proc syncStoreDebuggerPositionInto*(store: ReplayDataStore;
                                    editors: JsAssoc[cstring, EditorViewComponent];
                                    rrTicks: int, path: cstring, line: int;
                                    sourceGeneration: int = 0;
                                    sourceDigest: cstring = cstring"") =
  ## Mirror one session's debugger position into that session's store
  ## (`store`, with `editors` its tab's editors) so its StateVM's reactive
  ## pipeline sees the same rrTicks value — the session the move belongs to,
  ## whichever tab is on screen.
  if store.isNil:
    return
  let ticks = cast[uint64](rrTicks)
  store.updateDebuggerPosition(
    ticks, $path, line,
    sourceGeneration = sourceGeneration,
    sourceDigest = $sourceDigest)
  syncStoreCodeStateLineInto(store, editors, path, line)
  cdebug fmt"[PIPELINE] syncStoreDebuggerPosition(state): synced debugger rrTicks={ticks}"

proc redrawDynamically*(self: StateComponent) =
  # IsoNim is the primary renderer. All DOM updates are handled by
  # IsoNim reactive effects when the store signals change (via
  # syncStoreLocalsInto). No Karax DOM manipulation needed.
  discard

proc toValueHistoryRows(results: seq[HistoryResult]): seq[ValueHistoryRow] =
  ## Normalise the ``ct/updated-history`` wire rows into the
  ## backend-neutral shape ``StateVM`` stores.
  ##
  ## This is the single boundary at which the renderer-side
  ## ``HistoryResult`` (from the ``frontend/types.nim`` instantiation of
  ## the included ``common_types``, where ``langstring = cstring``) is
  ## converted. Keeping the conversion here — rather than letting the
  ## ViewModel name a type that exists in two incompatible copies — is
  ## what lets ``StateVM``/``state_view`` compile natively for the
  ## headless tests and removes the previous ``cast[seq[HistoryResult]]``.
  result = newSeq[ValueHistoryRow](results.len)
  for i, r in results:
    result[i] = ValueHistoryRow(
      locationTicks: BiggestInt(r.location.rrTicks),
      valueText: if r.value.isNil: "" else: statePanelValue(r.value).root.text)

method register*(self: StateComponent, api: MediatorWithSubscribers) =
  ## The pane subscribes to nothing: the panel host mounts the session's
  ## StateVM (`ui/panel_host`, from GoldenLayout's factory), the session's
  ## stop loader loads its locals, `ui_js` moves the store's debugger
  ## position, and the ViewModel asks for value histories.
  self.api = api

method onCompleteMove*(self: StateComponent, response: MoveState) {.async.} =
  self.location = response.location
  for _, value in self.values:
    value.location = response.location

  # Into the store of the tab that holds this component — the tab whose move
  # it is, shown or not — from that tab's editors. A component no tab holds
  # uses the pane's.
  let session = self.data.sessionOfComponent(self)
  let vm = sessionVMOf(session)
  let store = if vm.isNil: stateVMStore else: vm.store
  let editors =
    if session.isNil or session.ui.isNil: data.ui.editors
    else: session.ui.editors
  syncStoreDebuggerPositionInto(store, editors,
    response.location.rrTicks, response.location.path, response.location.line,
    response.location.sourceGeneration, response.location.sourceDigest)
