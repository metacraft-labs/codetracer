## Session switching for multi-replay sessions (M11).
##
## Implements the hide/show approach: each session keeps its own GL
## container alive in the DOM.  Switching sessions toggles CSS visibility
## on the per-session container divs instead of destroying and recreating
## the GoldenLayout instance.  This preserves Monaco editors and all
## GL-managed component state across tab switches.
##
## Each session owns its ViewModels (`session_viewmodels.nim`), so a switch
## does not copy any pane state between tabs: it shows the target's container
## and points the window's pane bridges at the target's ViewModels
## (`setSessionBindProc`, installed by `ui_js` — rule 2 of
## `GUI/Multi-Window-Tab-Management.md` §Tab Behavior: clicking a tab switches
## all panels to that session's data). What the tab being left showed stays in
## its own ViewModels (rule 6).
##
## To avoid circular imports (layout -> session_tabs -> session_switch ->
## layout), the actual ``initLayout`` call is wired in at runtime via
## ``setInitLayoutProc``.

import
  std/[strformat, jsffi, asyncjs],
  ../types,
  plugin_hooks,
  ../dap,
  ../event_helpers,
  ../renderer,
  menu,
  debug_toolbar,
  welcome_screen,
  search_results,
  session_viewmodels,
  panel_host,
  auto_hide,
  ../utils,
  ../lib/[logging, jslib]

from isonim/web/dom_api import nil
from ./tab_answer_routing import deliverPendingTabAnswers
from ../lsp_controller import syncLanguageServersWithWindowRecordings
from ../lsp_router import unregisterLspEditor
from ./test_results import forgetTestResultsVM
from ./ci_panel import forgetCiPanelVM
from ./cell_history import forgetTerminalOutputCell
from ./ci_log_tabs import ciLogTabsClosed, ciLogTabIds

import kdom except Location

# ---------------------------------------------------------------------------
# Deferred dependency on initLayout (avoids circular import)
# ---------------------------------------------------------------------------

type
  InitLayoutProc = proc(config: GoldenLayoutResolvedConfig,
                        containerElement: kdom.Element = nil) {.nimcall.}
  EnsureTabBarRendererProc = proc() {.nimcall.}
  SessionBindProc* = proc(session: ReplaySession)
    ## Point the window's pane bridges at `session`'s ViewModels.

var initLayoutImpl: InitLayoutProc = nil
var ensureTabBarRendererImpl: EnsureTabBarRendererProc = nil
var sessionBindImpl: SessionBindProc = nil
var sessionClosedImpl*: proc(sessionId: int) = nil
  ## Told the id of every tab `closeSession` closes — the Test Results
  ## pane forgets a test's tab with it (`Test-Results-Pane.md` §9.2). Set
  ## once by `ui_js`.

proc setInitLayoutProc*(p: InitLayoutProc) =
  ## Called once from layout.nim to wire in the real ``initLayout``.
  initLayoutImpl = p

proc setEnsureTabBarRendererProc*(p: EnsureTabBarRendererProc) =
  ## Called once from layout.nim to wire in the tab-bar renderer setup.
  ## This allows session creation to ensure the session-tab-bar
  ## direct mount exists even when ``initLayout`` is not called.
  ensureTabBarRendererImpl = p

proc setSessionBindProc*(p: SessionBindProc) =
  ## Called once by `ui_js` to wire in `bindWindowToSession`, which knows
  ## every pane module the window's bridges reach and which this module
  ## cannot import.
  sessionBindImpl = p

proc bindWindowTo(session: ReplaySession) =
  if not sessionBindImpl.isNil:
    try:
      sessionBindImpl(session)
    except CatchableError as e:
      cerror "session_switch: binding the window to the shown tab failed: " &
        e.msg

proc refreshSessionTabBar() =
  if not ensureTabBarRendererImpl.isNil:
    ensureTabBarRendererImpl()

# ---------------------------------------------------------------------------
# Session container helpers
# ---------------------------------------------------------------------------

proc sessionContainerId(index: int): cstring =
  ## DOM id for the session's GL container element.
  cstring("session-container-" & $index)

proc getSessionContainer(index: int): kdom.Element =
  ## Look up an existing session container by index.  May return nil.
  document.getElementById(sessionContainerId(index))

proc createSessionContainer(index: int): kdom.Element =
  ## Create a new session container div inside ``#ROOT`` and return it.
  ## The container starts hidden (CSS class ``hidden``) — the caller is
  ## responsible for showing it when it becomes the active session.
  ## GoldenLayout will create its own DOM structure inside the container
  ## when ``loadLayout`` is called, so no inner elements are needed.
  let container = document.createElement("div")
  container.id = sessionContainerId(index)
  container.class = cstring"session-container hidden"
  # The session tab is a scope element (Base-Keymaps §5.2: window, session
  # tab, pane, …), as on the terminal and GPUI: the desktop's scope path is
  # read off the DOM focus chain (`key_router.desktopScopePath`).
  container.setAttribute(cstring"data-scope-kind", cstring"tab")
  container.setAttribute(cstring"data-scope-id", cstring("tab:" & $(index + 1)))

  let root = document.getElementById(cstring"ROOT")
  if not root.isNil:
    root.appendChild(container)

  return container

proc destroySessionContainer(index: int) =
  ## Remove a session's GL container from the DOM and destroy its GL
  ## instance.  Used when closing a session tab.
  let container = getSessionContainer(index)
  if container.isNil:
    return
  container.parentNode.removeChild(container)

proc ensureBackgroundSessionContainer*(index: int): kdom.Element =
  ## Create (or reuse) `#session-container-<index>` in off-stage `.bg-preparing`
  ## mode so a calm same-workspace trace sub-tab lays out at full `#ROOT`
  ## dimensions without flashing over or disturbing the visible workspace.
  result = getSessionContainer(index)
  if result.isNil:
    result = document.createElement("div")
    result.id = sessionContainerId(index)
    result.class = cstring"session-container bg-preparing"
    result.setAttribute(cstring"data-scope-kind", cstring"tab")
    result.setAttribute(cstring"data-scope-id", cstring("tab:" & $(index + 1)))
    let root = document.getElementById(cstring"ROOT")
    if not root.isNil:
      root.appendChild(result)
  else:
    result.classList.remove(cstring"hidden")
    result.classList.add(cstring"bg-preparing")

proc promoteBackgroundSessionContainer*(index: int) =
  ## Move a finished `.bg-preparing` container into normal `.hidden` state
  ## right before `switchSession` atomically reveals it.
  let container = getSessionContainer(index)
  if not container.isNil:
    container.classList.remove(cstring"bg-preparing")
    container.classList.add(cstring"hidden")

proc destroyBackgroundSessionContainer*(index: int) =
  ## Clean up an off-stage container if a calm sub-tab load failed.
  destroySessionContainer(index)

proc callInitLayoutUnchecked(config: GoldenLayoutResolvedConfig,
                              container: kdom.Element) =
  ## Thin wrapper that calls ``initLayoutImpl`` as a normal Nim call.
  ## Exists so that ``callInitLayoutSafe`` can reference the call site
  ## inside a JS-level try/catch without emit-level variable resolution
  ## issues.
  initLayoutImpl(config, container)

proc callInitLayoutSafe(config: GoldenLayoutResolvedConfig,
                        container: kdom.Element): bool =
  ## Call initLayoutImpl wrapped in a JS-level try/catch to handle both
  ## Nim exceptions and native JS errors (e.g. from GoldenLayout).
  ## Returns true on success, false if an error was caught.
  if initLayoutImpl.isNil:
    return false
  # We use raw JS emit because Nim's ``except Exception:`` does not catch
  # native JS errors (TypeError, RangeError, etc.) — only Nim-derived
  # Exception objects.  The ``initLayout`` proc can throw native JS errors
  # from GoldenLayout's ``loadLayout`` call.
  {.emit: """
    try {
      `callInitLayoutUnchecked`(`config`, `container`);
      `result` = true;
    } catch (e) {
      console.warn("session_switch: initLayout failed:", e?.message || String(e));
      `result` = false;
    }
  """.}

# ---------------------------------------------------------------------------
# Public API
# ---------------------------------------------------------------------------

proc ensureLaunchCaptionModel*(data: Data; programMenu: MenuNode) =
  ## THE CAPTION BAR'S MODEL FOR THE WELCOME SCREEN A LAUNCH OPENS ON
  ## (issue #884): the menu component, if the window has none yet, and
  ## `programMenu` as the navigation menu's model (`data.ui.menuNode`).
  ##
  ## `ui_js.onWelcomeScreen` calls it before its first `tryInitLayout`. That
  ## handler is the only route into a welcome screen that neither
  ## `createUIComponents` (`onInit`, `onNoTrace`) nor `createNewSession` below
  ## runs before, and the first layout renders the menu shell once
  ## (`layout.ensureSharedRenderers`), only `if not data.ui.menu.isNil`. The
  ## shell then shows the navigation menu (the logo and its folders) only for
  ## a non-nil `menuNode` (`menu.buildMenuShellModel`, `showNavigation`), and
  ## the window buttons on Linux and Windows only once it is drawn at all
  ## (`GUI/Welcome-And-Sessions/Welcome-Screen.md` § "The caption bar over a
  ## welcome screen"). A "+" tab opened from the launch screen inherits both
  ## through `createNewSession`.
  ##
  ## `programMenu` is passed in rather than built here because the program
  ## menu (`ui_js.webTechMenu`) belongs to the renderer's entry module, which
  ## this one cannot import. The caller refreshes the command palette's index
  ## from it (`ui_js.refreshCommandPaletteMenuIndex`), as every other writer
  ## of `menuNode` does.
  ##
  ## `createNewSession` does not call this: it makes a menu component for the
  ## new tab unconditionally and copies the window's `menuNode` rather than
  ## building one, and routing it through here would change both.
  ##
  ## Exercised, on a fresh window `Data`, by
  ## `src/frontend/tests/launch_welcome_caption_model_test.nim`.
  doAssert not programMenu.isNil,
    "ensureLaunchCaptionModel: the launch's program menu is nil"
  if data.ui.menu.isNil:
    discard data.makeMenuComponent()
  data.ui.menuNode = programMenu

var beforeSessionSwitch*: proc() = nil
  ## Run by `switchSession` before it shows another recording's session,
  ## whatever started the switch: a tab's press, its `+`, the menu's new
  ## trace tab, a trace opened in a new tab. The desktop window's Agent
  ## Harbor half sets it (`ui/agent_harbor_sessions`) to hide a shown
  ## session's view, which otherwise stays over the session switched to.

proc switchSession*(data: Data, targetIndex: int)
  ## Forward declaration — defined below, called by createNewSession.

proc initNewSessionObject(data: Data; welcomeScreen: bool;
                          sourceSession: ReplaySession = nil): ReplaySession =
  ## Construct and register a fresh `ReplaySession` inheriting layout config
  ## and service move hooks without changing the visible active tab.
  let index = data.sessions.len
  let refSession =
    if not sourceSession.isNil: sourceSession
    elif data.sessions.len > 0: data.activeSession
    else: nil
  var session = newTabSession(data, data.ipc)
  session.services = Services(
    eventLog: EventLogService(),
    debugger: DebuggerService(
      locals: @[],
      registerState: JsAssoc[cstring, cstring]{},
      valueHistory: JsAssoc[cstring, ValueHistory()]{},
      paths: @[],
      skipInternal: true,
      skipNoSource: false,
      historyIndex: 1),
    editor: EditorService(
      open: JsAssoc[cstring, TabInfo]{},
      loading: @[],
      completeMoveResponses: JsAssoc[cstring, MoveState]{},
      closedTabs: @[],
      saveHistoryTimeoutId: -1,
      switchTabHistoryLimit: 2000,
      expandedOpen: JsAssoc[cstring, TabInfo]{},
      cachedFiles: JsAssoc[cstring, TabInfo]{},
      sourceRevisionCache: JsAssoc[cstring, cstring]{},
      pendingDiskSourceByPath: JsAssoc[cstring, cstring]{},
      addedDiffId: @[],
      changedDiffId: @[],
      deletedDiffId: @[],
      index: 1),
    calltrace: CalltraceService(
      callstackCollapse: (name: cstring"", level: -1),
      callstackLimit: CALLSTACK_DEFAULT_LIMIT,
      calltraceJumps: @[cstring""],
      nonLocalJump: true,
      isCalltrace: true,
      loadingArgs: initJsSet[cstring]()),
    history: HistoryService(),
    flow: FlowService(),
    trace: TraceService(),
    search: SearchService(
      paths: JsAssoc[cstring, bool]{},
      pluginCommands: JsAssoc[cstring, SearchSource]{},
      activeCommandName: cstring"",
      selected: 0),
    shell: ShellService())
  for service in [Service(session.services.eventLog),
                  Service(session.services.debugger),
                  Service(session.services.editor),
                  Service(session.services.calltrace),
                  Service(session.services.history),
                  Service(session.services.flow),
                  Service(session.services.search)]:
    service.data = data
  session.services.eventLog.debugger = session.services.debugger
  session.asyncSendCache = JsAssoc[cstring, JsAssoc[cstring, Future[JsObject]]]{}
  session.ui = Components(
    editors: JsAssoc[cstring, EditorViewComponent]{},
    idMap: JsAssoc[cstring, int]{value: 0, chart: 0},
    layoutSizes: LayoutSizes(startSize: true),
    monacoEditors: @[],
    traceMonacoEditors: @[],
    focusHistory: @[],
    editModeHiddenPanels: @[],
    editModeLayout: nil,
  )
  session.ui.menuNode = data.ui.menuNode
  session.ui.launchConfigs = data.ui.launchConfigs
  session.ui.mode = data.ui.mode
  session.ui.readOnly = data.ui.readOnly
  session.ui.fontSize = data.ui.fontSize
  for content in Content:
    session.ui.componentMapping[content] = JsAssoc[int, Component]{}
    session.ui.openComponentIds[content] = @[]

  session.ui.pageLoaded = data.ui.pageLoaded
  session.ui.initEventReceived = data.ui.initEventReceived
  session.connection = ConnectionState(
    connected: true,
    reason: ConnectionLossNone,
    detail: cstring""
  )
  session.network = Network(
    futures: JsAssoc[cstring, JsAssoc[cstring, JsObject]]{})
  session.pointList = PointListData()
  session.status = StatusState(
    lastDirection: DebForward,
    currentOperation: cstring"",
    currentHistoryOperation: cstring"",
    finished: false,
    stableBusy: false,
    historyBusy: false,
    traceBusy: false,
    hasStarted: false,
    lastAction: cstring"",
    operationCount: 0,
  )
  session.startOptions = StartOptions(
    loading: false,
    screen: true,
    welcomeScreen: welcomeScreen,
    inTest: false,
    record: false,
    edit: false,
    name: cstring"",
    frontendSocket: SocketAddressInfo(),
    backendSocket: SocketAddressInfo(),
    idleTimeoutMs: 10 * 60 * 1_000)
  session.maxRRTicks = 100_000

  let layoutOwner = if not refSession.isNil and not refSession.ui.isNil: refSession.ui else: data.ui
  if not layoutOwner.isNil and not layoutOwner.layout.isNil and not layoutOwner.layoutConfig.isNil:
    try:
      let resolved = layoutOwner.layout.saveLayout()
      session.savedLayoutConfig = cast[GoldenLayoutResolvedConfig](
        layoutOwner.layoutConfig.fromResolved(resolved))
    except:
      cwarn "session_switch: saveLayout for new session failed: " &
        getCurrentExceptionMsg()
  if session.savedLayoutConfig.isNil and not layoutOwner.isNil:
    session.savedLayoutConfig = layoutOwner.resolvedConfig

  data.sessions.add(session)
  let sourceServices = if not refSession.isNil: refSession.services else: data.activeSession.services
  wireSessionServiceMoves(data, session, sourceServices)

  let previousActiveSessionIndex = data.activeSessionIndex
  let previousBg = data.backgroundPreparingSession
  data.activeSessionIndex = index
  if not welcomeScreen:
    data.backgroundPreparingSession = true
  try:
    discard data.makeMenuComponent()
    discard data.makeBuildComponent()
    discard data.makeErrorsComponent()
    discard data.makeSearchResultsComponent()
    discard data.makeRequestPanelComponent(0)
    discard data.makeStatusComponent(
      data.buildComponent(0), data.errorsComponent(0), data.ui.searchResults)
    discard data.makeCommandPaletteComponent()
    if welcomeScreen:
      discard data.makeWelcomeScreenComponent()
  finally:
    data.activeSessionIndex = previousActiveSessionIndex
    data.backgroundPreparingSession = previousBg
  session

proc createBackgroundSubTabSession*(data: Data; parent: ReplaySession;
                                    kind, label: cstring): ReplaySession =
  ## Create a same-workspace trace sub-tab session in `loading` state attached
  ## to `parent`, keeping `data.activeSessionIndex` and the visible workspace
  ## completely calm until the sub-tab's trace and initial panel data are ready.
  let root =
    if not parent.isNil and parent.parentSessionId >= 0:
      var found: ReplaySession = parent
      for s in data.sessions:
        if not s.isNil and int(s.id) == parent.parentSessionId:
          found = s
          break
      found
    elif not parent.isNil:
      parent
    else:
      data.activeSession
  result = initNewSessionObject(data, welcomeScreen = false, sourceSession = root)
  result.parentSessionId = if root.isNil: -1 else: int(root.id)
  result.subTabKind = kind
  result.subTabLabel = label
  result.subTabState = cstring"loading"
  result.subTabError = cstring""
  result.calmSubTabLoad = true
  result.calmSubTabReadyScheduled = false
  clog "session_switch: created background sub-tab session " & $int(result.id) &
    " under workspace " & $result.parentSessionId & " (" & $label & ")"
  refreshSessionTabBar()

proc backgroundSubTabLayout*(session: ReplaySession;
                              recordingLayout: GoldenLayoutResolvedConfig):
    GoldenLayoutResolvedConfig =
  ## The layout a same-workspace recording sub-tab opens with: its RECORDING'S,
  ## the one the init answer carries (`recordingLayout`), as for a recording
  ## opened in a tab of its own. It becomes the sub-tab's own, so the sub-tab's
  ## first activation (`switchSession`) builds that and not something else.
  ##
  ## Not the workspace's arrangement, which `createBackgroundSubTabSession`
  ## cloned into `savedLayoutConfig`. A recording is a replay session, and a
  ## session's layout is its mode's (Mode-Transitions.md §4). The sub-tab must
  ## reveal its debugger panels when it becomes ready
  ## (Multi-Window-Tab-Management.md, "Smart calm in-place loading", rule 4).
  ## The workspace's edit arrangement has none of them, and it kept the Edit
  ## default's Constraints pane, which the Debug default does not place
  ## (Noir-Studio.md §9.2.1). The workspace is undisturbed either way: the
  ## sub-tab's layout is built in its own off-stage container.
  session.savedLayoutConfig = recordingLayout
  recordingLayout

proc createNewSession*(data: Data) =
  ## Create a new, empty ReplaySession and switch to it.
  ##
  ## The new session is a blank slate: it has default services, an empty
  ## editor, and inherits the current session's GL layout config so that
  ## the panel arrangement is preserved.  The actual trace loading into
  ## this session is handled separately (e.g. via the trace selector or
  ## IPC).
  ##
  ## This implements the core of M12: clicking "+" in the tab bar creates
  ## a new tab backed by its own ReplaySession.
  let index = data.sessions.len
  let session = initNewSessionObject(data, welcomeScreen = true)

  clog "session_switch: created new session " & $int(session.id) &
    " at position " & $index & " (total: " & $data.sessions.len & ")"

  # Switch to the newly created session.
  switchSession(data, index)

proc closeSession*(data: Data, targetIndex: int) =
  ## Close the session at ``targetIndex``.  Destroys its GL container and
  ## removes it from the sessions list.  When the closed session is the
  ## active one, we switch to an adjacent session first.  Refuses to close
  ## the last remaining session.
  if data.sessions.len <= 1:
    # Last tab — nothing to close.
    return
  if targetIndex < 0 or targetIndex >= data.sessions.len:
    cwarn "session_switch: closeSession index out of bounds: " &
      $targetIndex & " (have " & $data.sessions.len & " sessions)"
    return

  # If closing a top-level workspace root that has child sub-tabs, close the
  # child sub-tabs first (highest index down) so their replays stop cleanly.
  let rootCandidate = data.sessions[targetIndex]
  if not rootCandidate.isNil and rootCandidate.parentSessionId < 0:
    let rootId = int(rootCandidate.id)
    var childIndices: seq[int] = @[]
    for i, s in data.sessions:
      if not s.isNil and s.parentSessionId == rootId:
        childIndices.add(i)
    if childIndices.len > 0:
      for k in countdown(childIndices.len - 1, 0):
        closeSession(data, childIndices[k])
      # Re-locate the root after removing its children.
      var newRootIdx = -1
      for i, s in data.sessions:
        if s == rootCandidate:
          newRootIdx = i
          break
      if newRootIdx < 0 or data.sessions.len <= 1:
        return
      closeSession(data, newRootIdx)
      return

  clog "session_switch: closing session " & $targetIndex &
    " (total before: " & $data.sessions.len & ")"

  # Destroy the GL instance for the session being closed.
  let closingSession = data.sessions[targetIndex]
  if not sessionClosedImpl.isNil:
    sessionClosedImpl(int(closingSession.id))

  # Tell the main process to stop the replay for this session so the
  # Backend Manager can reclaim the child process.
  if not data.ipc.isNil and not data.ipc.isUndefined:
    data.ipc.send(cstring"CODETRACER::close-replay-session",
                  js{"replayId": closingSession.replayId})
  # Detach every component of the closing session from its event bus before
  # the session object is dropped.  The session owns its own `viewsApi`, so
  # this is mostly hygiene rather than a cross-session leak — but the panel
  # sinks that mirror into module-global ViewModel instances (Scratchpad,
  # Trace Log, Request Panel) are shared by all sessions, and a component
  # that is still subscribed can write into the panel of a session the user
  # has already closed (#612).
  if not closingSession.ui.isNil:
    # Its CI log tabs go with it, and so do their virtual files: the
    # `EditorVM` a tab drew may outlive the tab group (`ui/ci_log_tabs`).
    ciLogTabsClosed(ciLogTabIds(closingSession.ui.componentMapping[Content.CiLog]))
    for content, mapping in closingSession.ui.componentMapping:
      if mapping.isNil:
        continue
      for id, component in mapping:
        if component.isNil:
          continue
        try:
          component.unregister()
        except:
          cwarn "session_switch: unregister failed for component " & $id &
            " of session " & $targetIndex

  if not closingSession.ui.layout.isNil:
    try:
      {.emit: [closingSession.ui.layout, ".destroy();"].}
    except:
      cwarn "session_switch: GL destroy failed for session " & $targetIndex

  # Dispose the panes the panel host rendered in the closed tab — GoldenLayout's
  # destroy above may not have reached every host (an auto-hide pin moves a
  # pane's DOM out of its container) — before their session goes.
  let closingContainer = getSessionContainer(targetIndex)
  if not closingContainer.isNil:
    panel_host.disposePanelsIn(cast[dom_api.Element](closingContainer))

  # Remove the DOM container for the closed session.
  destroySessionContainer(targetIndex)

  # If closing the active session, switch to its parent workspace session
  # (when closing a child sub-tab) or an adjacent session first.
  if targetIndex == data.activeSessionIndex:
    var newActive = if targetIndex > 0: targetIndex - 1 else: targetIndex + 1
    if not closingSession.isNil and closingSession.parentSessionId >= 0:
      for i, s in data.sessions:
        if i != targetIndex and not s.isNil and
           int(s.id) == closingSession.parentSessionId:
          newActive = i
          break
    switchSession(data, newActive)

  # THE CLOSED TAB'S VIEWMODELS GO WITH IT: its debugger session, its store
  # and every effect its panel ViewModels own. No other tab holds a reference
  # to them — each tab has its own (`session_viewmodels.nim`) and the window's
  # bridges were moved to the adjacent tab just above — so nothing in another
  # tab can keep feeding or reading them. The window's list of Test Results
  # ViewModels its host installers ran on lets go of this tab's first.
  let closingVMs = viewModelsOf(closingSession)
  if not closingVMs.isNil:
    forgetTestResultsVM(closingVMs.testResultsVM)
    forgetCiPanelVM(closingVMs.ciPanelVM)
  # Cell History is the window's: a cell picked in this tab's Terminal Output
  # pane leaves it, with the ViewModel it came from.
  if not closingVMs.isNil and not closingVMs.vm.isNil:
    forgetTerminalOutputCell(closingVMs.vm.terminalOutputVM)
  # Its plugins stop with it (Extensibility-Model.md §11.8).
  if not pluginTabClosed.isNil and not closingSession.dapApi.isNil:
    pluginTabClosed(closingSession.dapApi.sessionId)
  disposeViewModels(closingSession)
  forgetAutoHideSession(int(closingSession.id))
  # Its editors leave the window's language-server documents: a client
  # started for another tab is sent no document, and no folder, of this one.
  if not closingSession.ui.isNil and not closingSession.ui.editors.isNil:
    for _, editor in closingSession.ui.editors:
      unregisterLspEditor(editor)

  # Remove the session from the list.
  data.sessions.delete(targetIndex)

  # Adjust activeSessionIndex after the deletion.
  if data.activeSessionIndex >= data.sessions.len:
    data.activeSessionIndex = data.sessions.len - 1
  elif data.activeSessionIndex > targetIndex:
    data.activeSessionIndex -= 1
  syncLanguageServersWithWindowRecordings()

  # Renumber remaining session container IDs to match their new indices.
  # After a deletion, containers at indices > targetIndex have stale IDs.
  let root = document.getElementById(cstring"ROOT")
  if not root.isNil:
    for i in 0 ..< data.sessions.len:
      let container = getSessionContainer(i)
      if container.isNil:
        # Try the old index (shifted by 1 for containers after the deleted one).
        let oldIdx = if i >= targetIndex: i + 1 else: i
        let oldContainer = document.getElementById(
          cstring("session-container-" & $oldIdx))
        if not oldContainer.isNil:
          oldContainer.id = sessionContainerId(i)

  # The containers' numbers moved with the sessions' positions; each pane
  # still shows the session of the tab that holds it.
  panel_host.refreshPanelSessions()
  refreshSessionTabBar()
  redrawAfterSessionSwitch()

proc switchSession*(data: Data, targetIndex: int) =
  ## Switch from the currently active replay session to ``targetIndex``.
  ##
  ## Does nothing when the target is already active or the index is out
  ## of bounds.  Instead of destroying and recreating the GL layout, this
  ## hides the current session's container and shows the target's.
  ## Each session's GL instance stays alive in the DOM.
  if targetIndex == data.activeSessionIndex:
    return
  if targetIndex < 0 or targetIndex >= data.sessions.len:
    cwarn "session_switch: target index out of bounds: " &
      $targetIndex & " (have " & $data.sessions.len & " sessions)"
    return

  clog "session_switch: switching from session " &
    $data.activeSessionIndex & " to " & $targetIndex
  if not beforeSessionSwitch.isNil: beforeSessionSwitch()

  # 1. Hide the current session's container.
  let currentContainer = getSessionContainer(data.activeSessionIndex)
  if not currentContainer.isNil:
    currentContainer.classList.add(cstring"hidden")

  # 2. Switch active session index — all Data forwarding templates now
  #    resolve to the target session's fields — and point the window's pane
  #    bridges at the target's ViewModels. The tab being left keeps what it
  #    showed in its own ViewModels; there is nothing to save or restore.
  let fromSessionId = int(data.activeSession.id)
  data.activeSessionIndex = targetIndex
  if data.sessions.len > 0 and not data.sessions[0].isNil and
     data.sessions[0] != data.activeSession:
    inheritSessionServiceCallbacks(data.activeSession.services,
                                   data.sessions[0].services)
  bindWindowTo(data.activeSession)
  syncLanguageServersWithWindowRecordings()
  # The edge strips are the tab's too: swap them before the target's layout
  # is first built below, so its `initLayout` fills the target's own.
  switchAutoHideSession(fromSessionId, int(data.activeSession.id))

  # 3. Show (or create) the target session's container.
  var targetContainer = getSessionContainer(targetIndex)
  if targetContainer.isNil:
    # First activation — create the container and initialise GL.
    targetContainer = createSessionContainer(targetIndex)

    let session = data.activeSession
    if session.ui.pageLoaded and session.ui.initEventReceived:
      if session.ui.layout.isNil and not session.trace.isNil:
        # Session has a trace: create UI components and initialise GL.
        if not session.savedLayoutConfig.isNil:
          session.ui.resolvedConfig = session.savedLayoutConfig
        data.createUIComponents()
        let ok = callInitLayoutSafe(data.ui.resolvedConfig, targetContainer)
        if not ok:
          cwarn "switchSession: initLayout failed for session " & $targetIndex
      elif session.ui.layout.isNil and session.startOptions.welcomeScreen:
        # Empty welcome session: mount the welcome surface and shared chrome
        # without creating GoldenLayout.
        let ok = callInitLayoutSafe(session.savedLayoutConfig, targetContainer)
        if not ok:
          cwarn "switchSession: welcome initLayout failed for session " &
            $targetIndex
      elif session.ui.layout.isNil:
        # Empty session (no trace) — ensure the tab bar renderer is alive.
        refreshSessionTabBar()

  # Show the target container.
  targetContainer.classList.remove(cstring"hidden")

  # 4. Redraw.  If the target session has UI components (layout exists),
  #    ask the renderer owner to refresh mounted UI surfaces so component
  #    reads pick up the newly active session data.
  #    Empty welcome sessions also own the singleton shared components, so
  #    redraw them even though they do not create a GoldenLayout instance.
  refreshSessionTabBar()
  # THE STATUS BAR FOLLOWS THE TARGET SESSION, whatever else is redrawn below.
  # `#status` shows only the active tab's `StatusComponent`; a notification
  # that reached the target while it was hidden — a replay that could not
  # start — has been waiting for this render, and the branch below is skipped
  # for a session that has neither a layout nor a welcome screen.
  if not data.ui.status.isNil:
    data.ui.status.redraw()
  # THE TOPBAR FOLLOWS THE TARGET SESSION'S MODE. `data.ui.mode` is per
  # session and the topbar is one bar shared by every tab, so without this a
  # Debug tab reached from an Edit tab kept the edit bar, and an Edit tab
  # reached from a Debug tab kept the stepping controls (#812). Recomposed
  # rather than re-shown, because the edit bar's listing is the target's too.
  debug_toolbar.syncTopbarToMode()
  debug_toolbar.ensureDebugToolbar()
  if not data.activeSession.ui.layout.isNil or data.activeSession.startOptions.welcomeScreen:
    if data.activeSession.startOptions.welcomeScreen:
      if not data.ui.welcomeScreen.isNil:
        data.ui.welcomeScreen.showWelcomeView()
        data.ui.welcomeScreen.requestWelcomeScreenRender()
    else:
      welcome_screen.clearIsoNimWelcomeScreen()
    redrawAfterSessionSwitch()
    if not data.ui.menu.isNil:
      discard windowSetTimeout(proc() = data.ui.menu.requestMenuRender(), 0)
      discard windowSetTimeout(proc() =
        debug_toolbar.ensureDebugToolbar(), 0)
    discard windowSetTimeout(proc() = requestFixedSearchRender(), 0)

  # 5. What reached the target while it was hidden, now that it is shown.
  deliverPendingTabAnswers(data.activeSession)
