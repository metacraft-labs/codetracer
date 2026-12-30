import
  std/[ async, jsffi, jsconsole, json, os, strformat ],
  results,
  window, traces, files, config, install, electron_vars, debugger, launch_config,
  recent_items, keybindings, load_admission, tab_answers, hcr_apply_edit,
  ipc_subsystems/socket,
  ../[ config, types, trace_metadata ],
  ../lib/[ jslib, electron_lib ],
  ../../common/[ paths, ct_logging ]

## Maximum number of recent traces/folders to show in the welcome screen.
## Using -1 (unlimited) caused 200+ MB of IPC data with thousands of traces,
## blocking the renderer for well over 15 seconds and causing test timeouts.
const RECENT_ITEMS_LIMIT = 50
var
  startedFuture: proc: void
  startedReceived = false

nodeProcess.on(cstring"uncaughtException", proc(err: JsObject) =
  # handle the error safely
  console.log cstring"[index]: uncaught exception: ", err)

nodeProcess.on(cstring"unhandledRejection", proc(reason: JsObject, promise: JsObject) =
  console.log cstring"[index]: unhandled promise rejection: ", reason)

proc asyncSleep*(ms: int): Future[void] =
  let future = newPromise() do (resolve: (proc: void)):
    discard windowSetTimeout(resolve, ms)
  return future

when not defined(server):
  proc debugSend*(self: js, f: js, id: cstring, data: js) =
    var values = loadValues(data, id)
    if ct_logging.LOG_LEVEL <= CtLogLevel.Debug:
      console.log data
    f.call(self, cast[cstring](id), data)

proc onStarted*(sender: js, response: js) {.async.} =
  # PLAT-68: the renderer is listening — its key router gets the user's
  # `keybindings.json` (imported once from the old files first), and again
  # whenever the file changes.
  startKeybindings()
  tellRunningEdit()
  # Every page answers its own handshake. A window opened after startup, or a
  # page reloaded after it, is sent its session then; the answer of the
  # startup's window — its first page, or one that reloaded while the startup
  # still waited — is the startup's, which goes on below and sends that page
  # everything (`window.answerIsStartups`).
  if not answerIsStartups():
    return
  startedReceived = true
  if not startedFuture.isNil:
    startedFuture()

    echo "Trying to send acp msg"

    mainWindow.webContents.send("CODETRACER::acp-receive-response", js{
      "test": cstring("hello from index"),
    })

const StartupAnnouncesAtStart = defined(server)
  ## Whether the startup replay is announced as soon as it starts. In the
  ## server (`ct host`) a page that connects is sent the cached announcement
  ## (`bootstrap_cache`) and `host_clients` binds the replay to a client from
  ## it, so it goes out at once, as it always has. On the desktop the one
  ## window must be listening, so it waits for `started()` (`init`).

proc started*: Future[void] =
  var future = newPromise() do (resolve: (proc: void)):
    if startedReceived:
      # Already answered: a page that reloaded while the startup was still
      # starting its replay answered its own handshake before the startup
      # asked, and answers only once.
      resolve()
      return
    if startedFuture.isNil:
      startedFuture = resolve
    mainWindow.webContents.send "CODETRACER::started", js{}
    discard windowSetTimeout(proc =
      if not startedReceived:
        discard started(), 100)
  return future

proc pushRecentItems(startOptions: StartOptions) {.async.} =
  ## Make sure the renderer holds the recent-traces / recent-folders lists, on
  ## every startup path that can put the welcome surface on screen.
  ##
  ## Issue #568: the lists used to be fetched only in the welcome-screen branch
  ## of ``init`` below, and the renderer only ever assigned them from the
  ## ``CODETRACER::welcome-screen`` message that branch sends.  A process
  ## started with ``ct run <program>`` took a different branch, so pressing the
  ## session tab bar's "+" opened an empty tab whose Recent Traces panel stayed
  ## empty for the whole lifetime of the process — while the same click after a
  ## welcome-screen launch listed them.
  ##
  ## ``recent_items.recentItemsChannel`` owns the decision of which paths need
  ## this push, so it can be (and is) tested headlessly; this proc is the
  ## adapter that performs it.
  ##
  ## Deliberately *eager* rather than a lazy renderer-side request: it reuses
  ## the exact data flow and freshness model the welcome path already has, needs
  ## no request channel and no in-flight state in the renderer, and cannot make
  ## the panel flash empty before filling in.  It is called only after the work
  ## that path's user is actually waiting for has completed, so the two
  ## ``codetracer trace-metadata`` child processes stay off the critical path.
  if not needsRecentItemsPush(startupPath(
      shellUi = startOptions.shellUi,
      withDeepReview = startOptions.withDeepReview,
      edit = startOptions.edit,
      welcomeScreen = startOptions.welcomeScreen)):
    return

  # `quitOnError = false`: these paths are already showing a live session, and
  # failing to list recent traces must never cost the user that session.
  let recentTraces = await electron_vars.app.findRecentTracesWithCodetracer(
    limit = RECENT_ITEMS_LIMIT, quitOnError = false)
  let recentFolders = await electron_vars.app.findRecentFoldersWithCodetracer(
    limit = RECENT_ITEMS_LIMIT, quitOnError = false)
  var recentTransactions: seq[StylusTransaction] = @[]
  if startOptions.stylusExplorer:
    recentTransactions = await electron_vars.app.findRecentTransactions(
      limit = RECENT_ITEMS_LIMIT, quitOnError = false)

  mainWindow.webContents.send RecentItemsMessage, js{
    recentTraces: recentTraces,
    recentFolders: recentFolders,
    recentTransactions: recentTransactions
  }

proc startShellUi*(main: js, config: Config): Future[void] {.async.} =
  debugPrint "start shell ui"
  main.webContents.send "CODETRACER::start-shell-ui", js{config: config}

proc onLoadCodetracerShell*(sender: js, response: js) {.async.} =
  await wait(1_000)
  await startShellUi(mainWindow, data.config)
  await wait(1_000)
  await started()

proc init*(config: Config, layout: js, helpers: Helpers) {.async.} =
  ## Start the session this process was launched for: a replay, an edit
  ## session, the welcome screen, the shell UI or a DeepReview.
  ##
  ## Works on the index process's own state, the global `config.data`, which
  ## every handler after startup reads. It used to take `dataArg: var
  ## ServerData` and work on `var data = dataArg` (an async proc cannot
  ## capture a `var` parameter), but `ServerData` is an `object`, so on the
  ## JS backend that was a COPY (`nimCopy`): the edit session's folder and
  ## save, and the start options' `isInstalled`, never reached the process
  ## state. A replay's trace did, but only because `prepareForLoadingTrace`
  ## assigns the global itself.
  debugPrint "index: init"
  # createData starts the renderer with session id 0. Keep its asynchronous
  # load addressed to that session even if the user opens/switches a tab.
  doAssert beginLoad(js{tab: 0}), "startup must own load admission"
  defer: finishLoad()
  let bypass = true

  data.config = config
  data.config.test = data.startOptions.inTest
  data.startOptions.isInstalled = isCtInstalled(data.config)
  data.config.skipInstall = data.startOptions.isInstalled

  if data.startOptions.shellUi:
    await wait(1_000)
    await startShellUi(mainWindow, data.config)
    await wait(1_000)
    await started()
    # A no-op for the shell UI (it hides the welcome surface entirely), but
    # every exit of `init` routes through the same decision so a new startup
    # path cannot silently skip it — see `index/recent_items.nim`.
    await pushRecentItems(data.startOptions)
    return

  if data.startOptions.withDeepReview:
    # DeepReview mode: skip trace loading and send the startup message
    # directly to the frontend renderer so it can initialise the
    # DeepReview component layout.
    debugPrint "start deepreview mode"
    await started()
    # Load and forward the EDITOR layout, not the debugging one this proc was
    # handed (RV-2; DeepReview-GUI.md §1.1).  `ct review <PATH>` never loads a
    # recording, so the debugging layout's EVENT LOG, CALLTRACE, TIMELINE and
    # TERMINAL OUTPUT panels came up present but empty — which reads as
    # missing data.  The editor layout omits exactly those, and
    # `loadReviewLayoutConfig` keeps the Agent Activity panel an editing
    # session would also hide, because it is the review's third pillar.
    #
    # This is still the same user layout file an editing session opens; the
    # renderer then *adds* nothing and removes nothing (issue #610), it only
    # brings the review's panels to the front of the stacks that host them.
    #
    # Only the dataset launch reaches this branch.  A review over a
    # diff-associated trace, and an agentic handoff, enter from the renderer
    # with a recording loaded, and keep the debugging layout.
    let reviewLayout = await mainWindow.loadReviewLayoutConfig(
      string(userLayoutDir / "default_edit_layout.json"))
    mainWindow.webContents.send "CODETRACER::start-deepreview", forLoadTab(js{
      config: data.config,
      layout: reviewLayout,
      startOptions: data.startOptions
    })
    # DeepReview is a normal window with a session tab bar, so its "+" opens a
    # welcome tab too (issue #568).
    await pushRecentItems(data.startOptions)
    return

  # TODO: leave this to backend/DAP if possible
  # Why the startup trace's replay did not start, or "": reported once the
  # renderer has its `init` below, because before that it has no window to
  # show it in.
  var replayFailure = cstring""
  if not data.startOptions.edit and not data.startOptions.welcomeScreen:
    if bypass:
      let trace = await electron_vars.app.findTraceWithCodetracer(data.startOptions.recordingID)
      if trace.isNil:
        errorPrint "trace is not found for ", data.startOptions.recordingID
        quit(1)
      data.trace = trace
      data.pluginClient.trace = trace
      # Started now, announced below: the renderer is not listening yet.
      replayFailure = await startReplayForTrace(trace.recordingId,
        nodeProcess.pid.to(int), announce = StartupAnnouncesAtStart)

  await started()
  # THE FIRST TAB LEARNS ITS REPLAY HERE, once the renderer listens. The
  # replay's `dap-replay-selected` used to go out from `startReplayForTrace`
  # above, before `started()` — the handshake that waits for the renderer to
  # answer — and was lost: the window's first tab never learned its replay
  # id. Harmless only while the main process selected replays by the TAB's id
  # (tab 0 and replay 0 coincided); its Stop found no replay to stop, closing
  # it stopped none, and once requests are selected by the replay the tab
  # names (`GUI/Multi-Window-Tab-Management.md` §Tab Behavior rule 8) its
  # requests named none. Sent before `init`, as it was before it: the
  # renderer holds it until its first trace load is ready for it
  # (`ui_js.onDapReplaySelected`) and gives the tab its replay at once.
  when not StartupAnnouncesAtStart:
    if replayFailure.len == 0 and startedReplayId() >= 0 and
        not data.startOptions.edit and not data.startOptions.welcomeScreen:
      announceReplaySelected(startedReplayId())
  let configSnapshot = data.config
  let startOptionsSnapshot = data.startOptions

  if not startOptionsSnapshot.edit and not startOptionsSnapshot.welcomeScreen:
    debugPrint "send ", "CODETRACER::init"
    debugPrint startOptionsSnapshot

    mainWindow.webContents.send(
      "CODETRACER::init",
      forLoadTab(js{
        home: paths.home.cstring,
        config: configSnapshot,
        layout: layout,
        helpers: helpers,
        startOptions: startOptionsSnapshot,
        bypass: bypass
    }))

    # echo "Trying to send acp msg"
    #
    # mainWindow.webContents.send("CODETRACER::acp-receive-response", js{
    #   "id": cstring("1"),
    #   "content": cstring("hello from index")
    # })
    #
    # mainWindow.webContents.send("CODETRACER::acp-receive-response", js{
    #   "id": cstring("2"),
    #   "content": cstring("hello from index again")
    # })

    # mainWindow.webContents.send("CODETRACER::acp-create-terminal", js{
    #   "id": cstring("2")
    # })

    if replayFailure.len > 0:
      # The session has no replay: say so, and load nothing into its panes
      # (a trace loaded over no backend is the empty editor this replaces).
      reportTraceLoadFailure(replayFailure)
    elif bypass:
      if not data.trace.isNil:
        await loadTrace(mainWindow, data.trace, data.config, helpers)

    try:
      let instanceClient = await startSocket(CT_DEBUG_INSTANCE_PATH_BASE & cstring($callerProcessPid), expectPossibleFail=true)
      instanceClient.on(cstring"data") do (data: cstring):
        let outputLine = data.trim.parseJsInt
        debugPrint "=> output line ", outputLine
        mainWindow.webContents.send cstring"CODETRACER::output-jump-from-shell-ui", outputLine
    except:
      debugPrint "index: warning: exception when starting instance client:"
      debugPrint "  that's ok, if this was not started from shell-ui!"


  elif startOptionsSnapshot.edit:
    let file = ($startOptionsSnapshot.name)
    var folder = startOptionsSnapshot.folder
    # The opened folder, which the Files pane's operations, its lazy loads
    # and a later mode switch read.
    data.workspaceFolder = folder
    var filenames = await loadFilenames(@[folder], traceFolder=cstring"", selfContained=false)
    var filesystem = await loadFilesystem(@[folder], traceFilesPath=cstring"", selfContained=false)
    var functions: seq[Function] = @[] # TODO load with rg or similar?
    var save = await getSave(@[folder], data.config.test)
    data.save = save
    let editLayout = await mainWindow.loadEditLayoutConfig(
      string(userLayoutDir / "default_edit_layout.json"))

    mainWindow.webContents.send "CODETRACER::no-trace", forLoadTab(js{
      path: startOptionsSnapshot.name,
      lang: save.project.lang,
      home: paths.home.cstring,
      layout: editLayout,
      helpers: helpers,
      startOptions: startOptionsSnapshot,
      config: configSnapshot,
      filenames: filenames,
      filesystem: filesystem,
      functions: functions,
      save: save
    })

    # Load and send launch configs for the workspace
    let launchConfigs = getLaunchConfigsForWorkspace(folder)
    if launchConfigs.len > 0:
      var configsJs: seq[JsObject] = @[]
      for i, config in launchConfigs:
        var envJs: seq[JsObject] = @[]
        for j in 0 ..< config.env.len:
          let envPair = config.env[j]
          envJs.add(js{key: envPair.key, value: envPair.value})
        configsJs.add(js{
          index: i,
          name: config.name,
          program: config.program,
          args: config.args,
          cwd: config.cwd,
          configType: config.configType,
          env: envJs
        })
      mainWindow.webContents.send "CODETRACER::launch-configs-loaded", forLoadTab(js{configs: configsJs})

  else:
    let recentTraces = await electron_vars.app.findRecentTracesWithCodetracer(limit=RECENT_ITEMS_LIMIT)
    let recentFolders = await electron_vars.app.findRecentFoldersWithCodetracer(limit=RECENT_ITEMS_LIMIT)
    var recentTransactions: seq[StylusTransaction] = @[]
    if data.startOptions.stylusExplorer:
      recentTransactions = await electron_vars.app.findRecentTransactions(limit=RECENT_ITEMS_LIMIT)
    mainWindow.webContents.send WelcomeScreenMessage, js{
      home: paths.home.cstring,
      layout: layout,
      startOptions: startOptionsSnapshot,
      config: configSnapshot,
      recentTraces: recentTraces,
      recentFolders: recentFolders,
      recentTransactions: recentTransactions
    }

  # Issue #568: the welcome branch above carries the recent lists inline; every
  # other startup path needs them pushed separately, or the welcome surface the
  # session tab bar's "+" opens has nothing to list.  `pushRecentItems` is a
  # no-op for the paths whose message already carried them.
  await pushRecentItems(startOptionsSnapshot)
