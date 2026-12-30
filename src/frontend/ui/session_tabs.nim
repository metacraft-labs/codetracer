## Session tab bar for multi-replay sessions (M10, M12).
##
## Renders a horizontal tab bar inside the caption/menu bar area (next
## to the omnibox), one tab per ``ReplaySession``. The active session
## is visually highlighted. With a single session (the current default)
## the bar is hidden via the ``.single-session`` CSS class.
##
## M12: The "+" button creates a new empty ReplaySession and switches
## to it. The new session inherits the current layout config so the
## panel arrangement is preserved.
##
## Rendering uses IsoNim WebRenderer for direct DOM construction while keeping
## the same CSS classes and DOM structure for backward compatibility with
## Playwright tests and CSS styling.

import
  std/strformat,
  session_switch,
  ../types,
  ../event_helpers,
  ../viewmodel/viewmodels/nim_tracing_vm,
  ../../common/view_vocabulary/sessions_bar_fit,
  ../viewmodel/views/isonim_session_tabs_view

export cleanPathBaseName

when defined(js):
  import isonim/web/web_renderer
  from isonim/core/owner import runWithOwner
  import isonim/web/dom_api as isonim_dom
  import ./measured_width
  from ../lib/jslib import windowSetTimeout
  import std/[jsffi, jsconsole]
  import kdom except Location
  import ../context_menu_item
  from ../viewmodel/views/context_menu_bridge import showContextMenu
  from ../platform_host import ctPlatform, can, capMultiWindow
  import ../viewmodel/input/dom_pointer
  from ../viewmodel/keymap/scope_path import TopBarScope
  import nim_agents_isonim_viewmodels
  import ../viewmodel/viewmodels/agent_harbor_tab_records

  proc requestSessionTabsRender*(data: Data)

  proc toggleClass(el: isonim_dom.Element; className: cstring) {.
    importcpp: "#.classList.toggle(#)".}
  proc addClass(el: isonim_dom.Element; className: cstring) {.
    importcpp: "#.classList.add(#)".}
  proc hasClass(el: isonim_dom.Element; className: cstring): bool {.
    importcpp: "#.classList.contains(#)".}
  proc setClass(el: isonim_dom.Element; className: cstring; on: bool) {.
    importcpp: "#.classList.toggle(#, #)".}
  proc clientWidth(el: isonim_dom.Element): int {.importcpp: "#.clientWidth".}
  proc windowInnerWidth(): int {.importjs: "(window.innerWidth | 0)".}
  proc setRootStyleProperty(name, value: cstring) {.importjs:
    "document.documentElement.style.setProperty(#, #)".}
  type DomRect = object
    left, bottom: int
  proc itemRect(selector: cstring): DomRect {.importjs:
    "((s) => { const e = document.querySelector(s); if (!e) return {left: 0, bottom: 0}; " &
    "const r = e.getBoundingClientRect(); return {left: Math.round(r.left), bottom: Math.round(r.bottom)}; })(#)".}
    ## Where the menu the Agent Harbor item opens goes: under the item.
  proc itemRight(selector: cstring): int {.importjs:
    "((s) => { const e = document.querySelector(s); if (!e) return 0; " &
    "return Math.round(e.getBoundingClientRect().right); })(#)".}
    ## Where the inbox's popover ends: at the inbox group's right edge.
  proc appendToDocumentBody(node: isonim_dom.Element) {.importjs: "document.body.appendChild(#)".}
  proc insertBeforeNode(parent, node, reference: isonim_dom.Element) {.importjs: "#.insertBefore(#, #)".}
  proc parentElement(node: isonim_dom.Element): isonim_dom.Element {.importjs: "#.parentNode".}
  proc addWindowResizeListener(handler: proc() {.closure.}) {.importjs: "window.addEventListener('resize', #)".}

  var resizeRenderInstalled = false
  var tabBarWidth: MeasuredWidth
    ## The bar's width, kept between renders (`ui/measured_width`): read again
    ## only after a resize of the window or of the bar.
  var observedTabBar: isonim_dom.Element
  var observingTabBar = false
    ## Whether a ResizeObserver watches `observedTabBar`.
  proc observeResize(el: isonim_dom.Element; onResize: proc() {.closure.}): bool
    {.importjs: "((el, cb) => { if (typeof ResizeObserver !== 'function') return false; new ResizeObserver(() => cb()).observe(el); return true; })(#, #)".}
  var resizeRenderPending = false

# ---------------------------------------------------------------------------
# Model derivation and direct rendering
# ---------------------------------------------------------------------------

proc sessionLabel(session: ReplaySession, index: int): cstring =
  ## Derive a human-readable label for a session tab or primary recording.
  ## Edit sessions use the workspace directory; replay sessions use the trace
  ## program; blank welcome sessions fall back to a generic tab label.
  if session.startOptions.edit and session.startOptions.folder.len > 0:
    return baseName(session.startOptions.folder)
  if not session.trace.isNil and session.trace.program.len > 0:
    return baseName(session.trace.program)
  cstring(fmt"Trace {index + 1}")

proc primaryRecordingLabel(session: ReplaySession, index: int): string =
  ## Label for sub-tab 1 (the workspace's primary trace/editor session):
  ## uses the recorded program name when a trace is loaded, else "Editor" for
  ## an edit-only workspace, else falls back to `sessionLabel`.
  if not session.isNil and not session.subTabLabel.isNil and
     session.subTabLabel.len > 0:
    return $session.subTabLabel
  if not session.isNil and not session.trace.isNil and
     not session.trace.program.isNil and session.trace.program.len > 0:
    return $baseName(session.trace.program)
  if not session.isNil and session.startOptions.edit:
    return "Editor"
  $sessionLabel(session, index)

proc workspaceFolderLabelOf(data: Data; session: ReplaySession;
                            hasSubTabs: bool; index: int): string =
  ## Workspace tab title: prefers the workspace folder basename when the
  ## session is an edit workspace or carries same-workspace trace sub-tabs;
  ## standalone single-trace replay tabs keep their distinct recorded program
  ## basename (e.g. `orb_client.c`, `orb_server.rs`).
  let startFolder =
    if session.isNil or session.startOptions.folder.isNil: ""
    elif not session.startOptions.edit and not hasSubTabs and
         not session.trace.isNil and not session.trace.program.isNil and
         session.trace.program.len > 0:
      ""
    else:
      $session.startOptions.folder
  let wsFolder =
    if data.isNil or data.workspaceFolder.isNil: ""
    else: $data.workspaceFolder
  let workdir =
    if session.isNil or session.trace.isNil or session.trace.workdir.isNil: ""
    else: $session.trace.workdir
  let program =
    if session.isNil or session.trace.isNil or session.trace.program.isNil: ""
    else: $session.trace.program
  workspaceTabTitle(startFolder, wsFolder, workdir, program, hasSubTabs, index)

const CaptionBarNoTraceClass* = "menu-shell--no-trace"
  ## On `#menu` while the active tab is an empty one (D-34): the debugger
  ## controls have nothing to drive there, so the stylesheet hides them.

proc activeSessionIsEmpty(data: Data): bool =
  ## A blank welcome tab: no trace loaded, and not an edit workspace — that
  ## one fills the same host with its own edit commands.
  if data.activeSessionIndex < 0 or data.activeSessionIndex >= data.sessions.len:
    return false
  let session = data.sessions[data.activeSessionIndex]
  session.trace.isNil and not session.startOptions.edit

proc subTabStateOf(session: ReplaySession): SessionSubTabState =
  if session.isNil:
    return sstReady
  case $session.subTabState
  of "loading": sstLoading
  of "failed": sstFailed
  else: sstReady

proc subTabLabelOf(session: ReplaySession; fallbackIndex: int): string =
  if not session.isNil and not session.subTabLabel.isNil and
     session.subTabLabel.len > 0:
    return $session.subTabLabel
  $sessionLabel(session, fallbackIndex)

proc buildWorkspaceTabModel(data: Data):
    tuple[records: seq[SessionTabRecord]; activeTabIndex: int] =
  ## Group `data.sessions` by top-level workspace root (`parentSessionId < 0`).
  ## Any child trace session (`parentSessionId == int(root.id)`) becomes a
  ## numbered sub-tab (`2`, `3`, …) inside its workspace tab beside sub-tab `1`
  ## (the workspace root itself).
  result.records = @[]
  result.activeTabIndex = 0
  if data.isNil:
    return

  for i, session in data.sessions:
    if session.isNil or session.parentSessionId >= 0:
      continue
    let tabIdx = result.records.len
    var children: seq[int] = @[]
    for j, cand in data.sessions:
      if not cand.isNil and cand.parentSessionId == int(session.id):
        children.add(j)

    let hasChildren = children.len > 0
    let workspaceLabel = workspaceFolderLabelOf(data, session, hasChildren, i)
    let primaryLabel = primaryRecordingLabel(session, i)

    var isTabActive = (i == data.activeSessionIndex)
    var subTabs: seq[SessionSubTabRecord] = @[]
    if hasChildren:
      subTabs.add(SessionSubTabRecord(
        id: $int(session.id),
        sessionIndex: i,
        number: 1,
        label: primaryLabel,
        tooltip: primaryLabel,
        kind: "main",
        state: sstReady,
        active: i == data.activeSessionIndex))
      for k, childIdx in children:
        let child = data.sessions[childIdx]
        let childActive = (childIdx == data.activeSessionIndex)
        if childActive:
          isTabActive = true
        let childState = subTabStateOf(child)
        let childLabel = subTabLabelOf(child, childIdx)
        let childErr = if child.subTabError.isNil: "" else: $child.subTabError
        let childKind =
          if child.subTabKind.isNil or child.subTabKind.len == 0: "trace"
          else: $child.subTabKind
        subTabs.add(SessionSubTabRecord(
          id: $int(child.id),
          sessionIndex: childIdx,
          number: k + 2,
          label: childLabel,
          tooltip: nimTraceSubTabTooltip(childLabel, $childState, childErr),
          kind: childKind,
          state: childState,
          active: childActive))

    if isTabActive:
      result.activeTabIndex = tabIdx
    result.records.add(SessionTabRecord(
      label: workspaceLabel,
      sessionIndex: i,
      subTabs: subTabs))

proc sessionTabRecords(data: Data): seq[SessionTabRecord] =
  buildWorkspaceTabModel(data).records

proc sessionIndexForTab(records: seq[SessionTabRecord]; tabIndex: int): int =
  if tabIndex < 0 or tabIndex >= records.len:
    return -1
  let rec = records[tabIndex]
  for sub in rec.subTabs:
    if sub.active and sub.state == sstReady:
      return sub.sessionIndex
  if rec.sessionIndex >= 0:
    return rec.sessionIndex
  tabIndex

proc sessionTabCallbacks(data: Data;
                         records: seq[SessionTabRecord]): SessionTabsCallbacks =
  SessionTabsCallbacks(
    onSelect: proc(index: int) =
      let sessionIdx = sessionIndexForTab(records, index)
      if sessionIdx >= 0:
        switchSession(data, sessionIdx),
    onClose: proc(index: int) =
      let sessionIdx = sessionIndexForTab(records, index)
      if sessionIdx >= 0:
        # Close the workspace root (which closes its child sub-tabs too).
        let rootIdx =
          if index >= 0 and index < records.len and records[index].sessionIndex >= 0:
            records[index].sessionIndex
          else:
            sessionIdx
        closeSession(data, rootIdx),
    onAdd: proc() = createNewSession(data),
    onToggleOverflow: proc() =
      when defined(js):
        let bar = isonim_dom.getElementById(
          isonim_dom.document,
          cstring SessionTabBarId)
        if not isonim_dom.isNodeNil(isonim_dom.Node(bar)):
          bar.toggleClass(cstring"overflow-open")
      else:
        discard,
    onSelectSubTab: proc(tabIndex: int; subTab: SessionSubTabRecord) =
      if subTab.state == sstReady and subTab.sessionIndex >= 0 and
         subTab.sessionIndex < data.sessions.len:
        switchSession(data, subTab.sessionIndex)
      elif subTab.state == sstLoading:
        if not data.viewsApi.isNil:
          data.viewsApi.infoMessage(cstring("Loading " & subTab.label & "\xE2\x80\xA6")),
    onDismissSubTab: proc(tabIndex: int; subTab: SessionSubTabRecord) =
      if subTab.sessionIndex >= 0 and subTab.sessionIndex < data.sessions.len:
        closeSession(data, subTab.sessionIndex))

# ---------------------------------------------------------------------------
# IsoNim WebRenderer rendering
# ---------------------------------------------------------------------------

when defined(js):
  proc scheduleResizeTabBarRender(data: Data) =
    tabBarWidth.invalidate()
    if resizeRenderPending:
      return
    resizeRenderPending = true
    discard windowSetTimeout(proc() =
      resizeRenderPending = false
      requestSessionTabsRender(data),
      50)

  proc measuredTabBarWidth(container: isonim_dom.Element; data: Data): int =
    ## Cached strip width kept between redraws and invalidated by
    ## ResizeObserver (triggering a debounced redraw so adaptive sub-tab
    ## labels collapse/expand automatically when the strip resizes).
    if not observingTabBar or observedTabBar != container:
      observedTabBar = container
      tabBarWidth.invalidate()
      observingTabBar =
        observeResize(container, proc() =
          scheduleResizeTabBarRender(data))
    if not observingTabBar:
      tabBarWidth.invalidate()
    tabBarWidth.widthOf(proc(): int = container.clientWidth)

  proc rowWidthPx(): int =
    ## CTF-M3 4e: an extra row's width, the sessions bar's row (`.ah-sb-row`):
    ## the window less 0.25rem at either end, and on macOS less the room the
    ## bar keeps for the traffic lights at the window's top-left, which the
    ## rows above the bar would otherwise run under
    ## (`.menu-shell--reserved-window-controls`, `menu_bar.styl`).
    result = windowInnerWidth() - 2 * SessionsBarRowInsetPx
    let menu = isonim_dom.getElementById(isonim_dom.document, cstring"menu")
    if not isonim_dom.isNodeNil(isonim_dom.Node(menu)) and
        menu.hasClass(cstring"menu-shell--reserved-window-controls"):
      result -= NativeWindowControlsInsetPx
    result = max(0, result)

  proc ensureSessionTabRowsHost(): isonim_dom.Element =
    ## CTF-M3 4e: the rows band's host, the first child of `#menu`, so the
    ## rows are above the bar's line (`session_tabs.styl`); nil without a
    ## `#menu`.
    result = isonim_dom.getElementById(isonim_dom.document,
                                       cstring SessionTabRowsHostId)
    if not isonim_dom.isNodeNil(isonim_dom.Node(result)):
      return
    let menu = isonim_dom.getElementById(isonim_dom.document, cstring"menu")
    if isonim_dom.isNodeNil(isonim_dom.Node(menu)):
      return
    result = isonim_dom.createElement(isonim_dom.document, cstring"div")
    isonim_dom.setAttribute(result, cstring"id", cstring SessionTabRowsHostId)
    let first = isonim_dom.Node(menu).firstChild
    if isonim_dom.isNodeNil(first):
      discard isonim_dom.appendChild(isonim_dom.Node(menu), isonim_dom.Node(result))
    else:
      insertBeforeNode(menu, result, isonim_dom.Element(first))

  proc ensureSessionTabBarHost(): isonim_dom.Element =
    ## Return the static tab-bar host, creating it if an older shell or test
    ## harness did not include the index.html node.
    result = isonim_dom.getElementById(
      isonim_dom.document,
      cstring SessionTabBarId)
    if not isonim_dom.isNodeNil(isonim_dom.Node(result)):
      return

    result = isonim_dom.createElement(isonim_dom.document, cstring"div")
    isonim_dom.setAttribute(result, cstring"id", cstring SessionTabBarId)
    isonim_dom.setAttribute(result, cstring"class", cstring SessionTabBarClass)

    let menu = isonim_dom.getElementById(isonim_dom.document, cstring"menu")
    if not isonim_dom.isNodeNil(isonim_dom.Node(menu)):
      discard isonim_dom.appendChild(isonim_dom.Node(menu), isonim_dom.Node(result))
      return

    let rootContainer = isonim_dom.getElementById(
      isonim_dom.document,
      cstring"root-container")
    if isonim_dom.isNodeNil(isonim_dom.Node(rootContainer)):
      appendToDocumentBody(result)
    else:
      insertBeforeNode(rootContainer.parentElement(), result, rootContainer)

  proc installResizeRender(data: Data) =
    if resizeRenderInstalled:
      return
    resizeRenderInstalled = true
    addWindowResizeListener(proc() =
      tabBarWidth.invalidate()
      if resizeRenderPending:
        return
      resizeRenderPending = true
      discard windowSetTimeout(proc() =
        resizeRenderPending = false
        requestSessionTabsRender(data),
        50))

  proc sessionTabIndexOf(el: JsObject): int {.importjs:
    "((e) => { const t = (e && e.closest) ? e.closest('.session-tab') : null; " &
    "const m = (t && t.id) ? /^session-tab-(\\d+)$$/.exec(t.id) : null; " &
    "return m ? parseInt(m[1], 10) : -1; })(#)".}
  proc closestSessionTab(el: JsObject): JsObject {.importjs:
    "((e) => (e && e.closest) ? e.closest('.session-tab') : null)(#)".}

  proc closestCarrier(el: JsObject): JsObject {.importjs:
    "((e) => (e && e.closest) ? e.closest('[data-ct-operation]') : null)(#)".}

  type
    CaptionBarAgentHarbor* = object
      ## The Agent Harbor half of the caption bar (CTF-M3, CTF-M7): the
      ## opened sessions' tabs, the item and the inbox group. A window that
      ## runs Agent Harbor installs it (`installCaptionBarAgentHarbor`; the
      ## desktop's `ui/agent_harbor_sessions`); a window without it draws
      ## the recordings' tabs alone. So the bar asks whether this window has
      ## Agent Harbor rather than which deployment it is in.
      start*: proc(onChange: proc())
        ## Starts following the window's sessions (once); `onChange` asks
        ## for the strip again.
      strip*: proc(): SessionTabStripVM
      inbox*: proc(): InboxVM
      shownSession*: proc(): string
        ## The id of the session whose tab is shown, "" for none.
      inboxOpen*: proc(): bool
      showRecordings*: proc()
      showSession*: proc(id: string)
      closeSessionTab*: proc(id: string)
      openSessionList*: proc(x, y: int)
      openInbox*: proc(right, top: int)
      stepInbox*: proc(next: bool): string

  var captionBarAgentHarbor: CaptionBarAgentHarbor

  proc installed(bar: CaptionBarAgentHarbor): bool =
    not bar.start.isNil and not bar.strip.isNil and not bar.inbox.isNil and
      not bar.shownSession.isNil and not bar.inboxOpen.isNil and
      not bar.showRecordings.isNil and not bar.showSession.isNil and
      not bar.closeSessionTab.isNil and not bar.openSessionList.isNil and
      not bar.openInbox.isNil and not bar.stepInbox.isNil

  proc installCaptionBarAgentHarbor*(bar: CaptionBarAgentHarbor) =
    ## Gives the caption bar its Agent Harbor half. Every hook must be set:
    ## a partial installation is refused, so the bar never draws a session's
    ## tab it cannot open or close.
    doAssert bar.installed, "a caption bar's Agent Harbor needs every hook"
    captionBarAgentHarbor = bar

  # The callbacks and records of the bar as last drawn: what a routed press
  # on one of its elements performs (`runSessionTabOperation`).
  var shownCallbacks: SessionTabsCallbacks
  var shownRecords: seq[SessionTabRecord]
  var sessionTabPressesInstalled = false

  proc installSessionTabPresses() =
    ## The procedure for each operation the bar's elements carry
    ## (Input-Routing-And-Keymaps.md section 5.1): the window's one pointer
    ## listener resolves a press on the bar through the pointer keymap and
    ## runs it on the element pressed. Once per window.
    if sessionTabPressesInstalled:
      return
    sessionTabPressesInstalled = true
    for operation in SessionTabBarOperations:
      # Each procedure keeps its own `op`: a closure made in a loop body
      # shares that body's variables, so without `closureScope` every
      # procedure ran the last operation listed (Next on the inbox), and no
      # press on the bar did what it named.
      closureScope:
        let op = operation
        registerElementOperation(op, proc(press: ElementPress): bool =
          # The operation the router resolved is `op`; the element names it
          # too, unless the press was a row's (a tab's `Click`).
          runCarriedOperation(shownCallbacks, shownRecords, proc(name: string): string =
            if name == OperationAttribute: op
            else: attributeOf(press.element, name)))

  var openInNewWindowInstalled = false

  proc installOpenInNewWindowMenu(data: Data) =
    ## Multi-Window-Tab-Management.md §"Multi-Window Behavior" (3): a
    ## right-click on a session tab offers "Open in New Window", which asks
    ## the main process for a secondary window on that session
    ## (`CODETRACER::open-new-window`, `index/window.onOpenNewWindow`).
    ##
    ## The press is the pointer keymap's (Input-Routing §5.1): the strip is
    ## the `topBar` scope (`data-ct-pane`), a session tab its `tab` element
    ## (this hit test), and a right click on it resolves to
    ## `context-menu.open`, which the desktop's fallback hands to the menu
    ## registered for the scope here. No listener on the tab itself.
    ## Desktop only: the web build has no second window (`capMultiWindow`).
    if openInNewWindowInstalled:
      return
    openInNewWindowInstalled = true
    registerHitTest(TopBarScope, proc(target, event: JsObject): ElementHit =
      let tab = closestSessionTab(target)
      let carrier = closestCarrier(target)
      # A primary press on a control inside a tab (its close button, a
      # trace sub-tab) is that control's, with the operation it carries; a
      # right press (button 2) anywhere on a tab is the tab's, for its menu.
      if not carrier.isNil and not carrier.isUndefined and carrier != tab and
         event["button"].to(int) != 2:
        ElementHit(element: carrier, kind: "button")
      elif tab.isNil or tab.isUndefined: ElementHit()
      else: ElementHit(element: tab, kind: "tab"))
    registerPaneMenu(TopBarScope, proc(press: ElementPress): bool =
      let tabIndex = sessionTabIndexOf(press.element)
      if tabIndex < 0:
        return false
      let x = press.event.clientX.to(int)
      let y = press.event.clientY.to(int)
      # Resolve the visible top-level tab index to its underlying session.
      let model = buildWorkspaceTabModel(data)
      let sessionIdx = sessionIndexForTab(model.records, tabIndex)
      let session =
        if sessionIdx >= 0 and sessionIdx < data.sessions.len:
          data.sessions[sessionIdx]
        else:
          nil
      if session.isNil:
        return false
      let tabId = int(session.id)
      showContextMenu(@[ContextMenuItem(
        name: cstring"Open in New Window", hint: cstring"",
        handler: proc(e: kdom.Event) =
          console.log cstring"session_tabs: open tab in a new window: ", tabId
          data.ipc.send(cstring"CODETRACER::open-new-window",
                        js{sessionId: tabId}))], x, y)
      true)

  var lastDrawnBar: isonim_dom.Element
  var lastDrawnSignature = ""
    ## The strip the last draw went into, and what it showed
    ## (`renderIsoNimSessionTabs`).

  proc drawIsoNimSessionTabs(data: Data) =
    ## Build the session tab bar DOM using IsoNim WebRenderer and
    ## render directly into `#session-tab-bar`.
    ##
    ## Structure:
    ##   div#session-tab-bar.session-tab-bar[.single-session|.has-subtabs]
    ##     div.session-tab[.active][.has-subtabs]#session-tab-{i}
    ##       span.session-tab-label
    ##       div.session-subtabs.ah-rec-switch (when >= 2 sub-tabs or loading)
    ##         button.session-subtab.ah-rec-button[data-ct-subtab="1"] ...
    ##       span.session-tab-close            (only when multiple)
    ##     div.session-tab-add                 (the "+" button)
    let container = ensureSessionTabBarHost()
    if isonim_dom.isNodeNil(isonim_dom.Node(container)):
      return

    let model = buildWorkspaceTabModel(data)
    let stripWidth = measuredTabBarWidth(container, data)
    # The strip's records: the recordings' workspace tabs (each with its
    # trace sub-tabs) and, in a window that runs Agent Harbor (the desktop's,
    # `installCaptionBarAgentHarbor`), then the opened Agent Harbor
    # sessions' (D88), whose feed the main process serves (D92).
    let ah = captionBarAgentHarbor
    let withAgentHarbor = ah.installed
    if withAgentHarbor:
      ah.start(proc() = requestSessionTabsRender(data))
    let replays = model.records
    let replayCount = replays.len
    let strip = if withAgentHarbor: ah.strip() else: nil
    let records = if withAgentHarbor: stripRecords(replays, strip) else: replays
    let active =
      if withAgentHarbor:
        activeStripIndex(model.activeTabIndex, replayCount, strip,
                         ah.shownSession())
      else: model.activeTabIndex
    # CTF-M3 4e: the shared fit, as GPUI's caption bar and the terminal's
    # top bar place their tabs (`captionStripWebFitOf`): on the line, on the
    # rows above it, or behind the overflow button.
    let fit = captionStripWebFitOf(records.len, active, stripWidth, rowWidthPx())
    let rowsHoldTabs = fit.mode == sfRows
    let visibleCount = if rowsHoldTabs: records.len else: fit.inline.len
    let subTabMode = resolveSubTabDisplayMode(records, stripWidth)
    let item =
      if withAgentHarbor: itemRecord(strip, roomy = visibleCount >= records.len)
      else: AgentHarborItemRecord()
    let group =
      if withAgentHarbor: inboxGroupRecord(ah.inbox())
      else: InboxGroupRecord()
    # The strip as drawn: its tabs, sub-tabs, display mode, the active one
    # and how many fit.
    #
    # Every redraw asks for the strip again (`ui/menu.nim`), and drawing it
    # replaces every node in it. A press on "+" or a tab whose release came
    # after such a redraw went down on one node and up on another, so the
    # browser sent no click and the press did nothing: on a busy window the
    # first click on "+" often opened no tab. The strip is only drawn again
    # when what it shows has changed (with Agent Harbor, the item's words,
    # the inbox group's state and whether its popover is open, too).
    var signature = $active & "/" & $visibleCount & "/" & $subTabMode &
                    "/" & $fit.rows & "/" & $fit.chipRow
    for record in records:
      signature.add "/" & record.label
      if record.subTabs.len > 0:
        signature.add "["
        for sub in record.subTabs:
          signature.add sub.id & ":" & $sub.number & ":" & $sub.state & ":" &
                        (if sub.active: "1" else: "0") & ":" & sub.label & ":" &
                        sub.tooltip & ","
        signature.add "]"
    if withAgentHarbor:
      signature.add "/" & item.text & "/" & item.tooltip
      signature.add "/" & $group.shown & "/" & group.badge & "/" & group.badgeRole &
        "/" & $group.muted & "/" & $group.prevEnabled & "/" & $group.nextEnabled &
        "/" & $group.autoOn & "/" & group.bellTitle & "/" & $ah.inboxOpen()
    if container == lastDrawnBar and signature == lastDrawnSignature and
        not isonim_dom.isNodeNil(isonim_dom.Node(container).firstChild):
      return
    lastDrawnBar = container
    lastDrawnSignature = signature

    let r = WebRenderer()
    let overflowWasOpen = container.hasClass(cstring"overflow-open")
    # The recordings' tabs keep their own callbacks (a tab's index among
    # `replays` is the one `sessionTabCallbacks` maps to its session); the
    # Agent Harbor tabs after them get the session's.
    var callbacks = sessionTabCallbacks(data, replays)
    if withAgentHarbor:
      let base = callbacks
      callbacks.onSelect = proc(index: int) =
        let target = targetOf(index, replayCount, ah.strip())
        case target.kind
        of stReplay:
          ah.showRecordings()
          base.onSelect(target.replay)
        of stAgentSession: ah.showSession(target.sessionId)
        of stNone: discard
      callbacks.onClose = proc(index: int) =
        let target = targetOf(index, replayCount, ah.strip())
        case target.kind
        of stReplay: base.onClose(target.replay)
        of stAgentSession: ah.closeSessionTab(target.sessionId)
        of stNone: discard
      callbacks.onSelectSubTab = proc(tabIndex: int; subTab: SessionSubTabRecord) =
        # A ready trace replaces the shown Agent Harbor session, as its
        # tab's own press does; a loading one only says so.
        if subTab.state == sstReady:
          ah.showRecordings()
        base.onSelectSubTab(tabIndex, subTab)
      callbacks.onAgentHarbor = proc() =
        let rect = itemRect(cstring("." & SessionTabAgentHarborClass))
        ah.openSessionList(rect.left, rect.bottom)
      # The inbox group (CTF-M7 4b): the bell opens the inbox's popover
      # under the group; Previous and Next are the window's Alt+[ / Alt+].
      callbacks.onInboxBell = proc() =
        let rect = itemRect(cstring("." & SessionTabInboxBellClass))
        ah.openInbox(itemRight(cstring("." & SessionTabInboxGroupClass)),
                     rect.bottom + 2)
      callbacks.onInboxPrevious = proc() = discard ah.stepInbox(false)
      callbacks.onInboxNext = proc() = discard ah.stepInbox(true)
    shownCallbacks = callbacks
    shownRecords = records
    installSessionTabPresses()
    renderSessionTabsInto(
      r,
      container,
      records,
      active,
      visibleCount,
      callbacks,
      subTabMode,
      agentHarbor = item,
      inboxGroup = group,
      rowsHoldTabs = rowsHoldTabs)
    if overflowWasOpen:
      container.addClass(cstring"overflow-open")
    # CTF-M3 4e: the rows band above the line, and its height, which the
    # caption bar's height takes in, so everything under the bar moves down
    # by it (`--session-tab-rows-height`, `shared_widgets.styl`).
    let rowsHost = ensureSessionTabRowsHost()
    if not isonim_dom.isNodeNil(isonim_dom.Node(rowsHost)):
      let rowsNode = isonim_dom.Node(rowsHost)
      while not isonim_dom.isNodeNil(rowsNode.firstChild):
        discard isonim_dom.removeChild(rowsNode, rowsNode.firstChild)
      if fit.rows.len > 0:
        discard isonim_dom.appendChild(rowsNode, isonim_dom.Node(
          renderSessionTabRows[WebRenderer, isonim_dom.Element](r, records,
            active, fit.rows, fit.chipRow, callbacks, subTabMode,
            fit.rowStarts)))
    setRootStyleProperty(cstring SessionTabRowsHeightVar,
                         cstring($rowsBandPx(fit.rows.len) & "px"))
    if ctPlatform().can(capMultiWindow):
      # The strip is the `topBar` press scope (scope_path.TopBarScope). A
      # platform with no second window (the web) has nothing to offer here.
      isonim_dom.setAttribute(container, cstring"data-ct-pane", cstring TopBarScope)
      installOpenInNewWindowMenu(data)

    # Every tab switch comes through here, so this is where `#menu` learns
    # whether the active tab is empty.
    let menu = isonim_dom.getElementById(isonim_dom.document, cstring"menu")
    if not isonim_dom.isNodeNil(isonim_dom.Node(menu)):
      menu.setClass(cstring CaptionBarNoTraceClass, activeSessionIsEmpty(data))

  proc renderIsoNimSessionTabs*(data: Data) =
    ## Draws the strip (`drawIsoNimSessionTabs`) with no reactive owner.
    ##
    ## The strip is not reactive: every draw replaces its nodes, and their
    ## listeners go with them. But IsoNim ties a listener to the owner current
    ## when it is added, and disposes of it when that owner is cleaned up
    ## (`nondet.listen`). A draw asked for from inside an effect (the Agent
    ## Harbor strip's or the inbox's, through `startAgentHarborSessions`'s
    ## redraw) would hand every press handler on the strip to that effect,
    ## and the effect's next run would remove them: the strip stayed drawn,
    ## and its buttons, Previous and Next among them, answered nothing. With
    ## no owner, nothing removes a listener but its node.
    runWithOwner(nil, proc() = drawIsoNimSessionTabs(data))

  proc requestSessionTabsRender*(data: Data) =
    ## Refresh the direct IsoNim tab-bar mount after explicit session state
    ## changes. This replaces the previous Karax host stub and global redraw
    ## callback path.
    installResizeRender(data)
    renderIsoNimSessionTabs(data)
else:
  proc requestSessionTabsRender*(data: Data) =
    discard
