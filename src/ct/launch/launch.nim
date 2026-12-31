import
  std/[ json, options, os, osproc, strutils ],
  ../../common/[ paths, types, intel_fix, install_utils,
                trace_index, install_progress ],
  ../utilities/[ git ],
  ../cli/[ logging, list, help, build, print_trace],
  ../online_sharing/[ upload, download, delete, remote,
                      activate_command, check_license_command, remote_config,
                      licence_renewal ],
  ../trace/[ replay, record, run, metadata, host, import_command, trace_forward,
             replay_backend_env ],
  ../ci/[ ci_commands, mcl_credentials ],
  ../codetracerconf,
  ../cli/ct_completion,
  ../review_cli,
  ../review_session,
  ../globals,
  ../stylus/[deploy, record, arb_node_utils],
  ../doctor,
  ../plugins_cli,
  ../trust_cli,
  ../extensions_cli,
  ui_dispatch,
  ../gfx_replay,
  backends,
  electron,
  help_delegate,
  recording_id_env,
  results,
  json_serialization
from ../trace/recorder_output import exitCodeToQuitWith

when defined(linux):
  import ../../common/bpf_install

proc unescapeEnvValue(s: string): string =
  ## Unescape common escape sequences in .env file values.
  ## Handles: \n, \r, \t, \\, \", \'
  ## Also strips surrounding quotes if present.
  var value = s
  # Strip surrounding quotes if present
  if value.len >= 2:
    if (value[0] == '"' and value[^1] == '"') or
        (value[0] == '\'' and value[^1] == '\''):
      value = value[1 ..< ^1]

  result = newStringOfCap(value.len)
  var i = 0
  while i < value.len:
    if value[i] == '\\' and i + 1 < value.len:
      case value[i + 1]
      of 'n': result.add('\n')
      of 'r': result.add('\r')
      of 't': result.add('\t')
      of '\\': result.add('\\')
      of '"': result.add('"')
      of '\'': result.add('\'')
      else:
        # Unknown escape, keep as-is
        result.add(value[i])
        result.add(value[i + 1])
      i += 2
    else:
      result.add(value[i])
      i += 1

proc loadEnvFiles(
    envFiles: seq[string],
    nullSeparated: bool,
    deleteAfterLoad: bool) =
  ## Load environment variables from files in order.
  ## nullSeparated: if true, entries are separated
  ## by null bytes (from 'env -0'); if false, entries
  ## are newline-separated KEY=VALUE lines with
  ## escape sequences.
  ## deleteAfterLoad: if true, delete the file after
  ## loading.
  ## Later files override earlier ones.
  for envFile in envFiles:
    if not fileExists(envFile):
      continue
    try:
      if nullSeparated:
        let content = readFile(envFile)
        for entry in content.split('\0'):
          if entry.len == 0:
            continue
          let eqPos = entry.find('=')
          if eqPos > 0:
            let key = entry[0 ..< eqPos]
            let value = entry[eqPos + 1 .. ^1]
            putEnv(key, value)
      else:
        for line in lines(envFile):
          let trimmed = line.strip()
          # Skip empty lines and comments
          if trimmed.len == 0 or trimmed.startsWith("#"):
            continue
          let eqPos = trimmed.find('=')
          if eqPos > 0:
            let key = trimmed[0 ..< eqPos]
            let value = unescapeEnvValue(trimmed[eqPos + 1 .. ^1])
            putEnv(key, value)
    finally:
      if deleteAfterLoad:
        try:
          removeFile(envFile)
        except CatchableError:
          discard

proc publishReplayBackendOptions*(
    given: openArray[(string, Option[string])]): bool =
  ## Decide `ct replay`'s replay-engine options (`--thread-sync-order`,
  ## `--os-simulation`, and their environment twins) and publish the twins
  ## into this process's environment, which every process started from here
  ## inherits (`trace/replay_backend_env.nim`).  A bad value is printed,
  ## naming the flag or the variable that gave it, and exits 1 before
  ## anything is launched.  Returns whether a twin was published.
  ##
  ## Called for the Electron replay below and for the `--ui` handoffs in the
  ## `codetracer.nim` prologue, so every front-end gets the same decision.
  let forwarding = replayBackendForwarding(given,
    proc (name: string): string = getEnv(name))
  if forwarding.refusal.len > 0:
    for line in forwarding.refusal:
      errorMessage(line)
    quit(1)
  for (name, value) in forwarding.env:
    putEnv(name, value)
  forwarding.env.len > 0

proc runInitial*(conf: CodetracerConf; uiSelection: string = "") =
  ## `uiSelection` is PLAT-1's resolved front-end name (`electron`, `gui`,
  ## `tui`, `webui`), or "" when the command does not present a session.
  ##
  ## Only `ct run` reads it, and the reason it has to be carried this far is
  ## structural: every other session-presenting command knows what it is
  ## opening when the prologue runs, so the prologue can hand off there and
  ## then.  `ct run` RECORDS first, and only afterwards does it have a
  ## recording to present -- see `trace/run.nim`, which re-enters this binary
  ## as `ct replay --id=<id>` and therefore has to say `--ui` again.
  # TODO should this be here?
  workaroundIntelECoreProblem()

  # Load environment variables from env files.
  # This is needed when CodeTracer is launched via macOS 'open' command,
  # which doesn't preserve the shell environment.
  # Temporary files are loaded first (and deleted), then persistent files.
  # Later files override earlier ones within each category.
  if conf.tmpEnv0Files.len > 0:
    loadEnvFiles(
      conf.tmpEnv0Files,
      nullSeparated = true, deleteAfterLoad = true)
  if conf.tmpEnvFiles.len > 0:
    loadEnvFiles(
      conf.tmpEnvFiles,
      nullSeparated = false, deleteAfterLoad = true)
  if conf.env0Files.len > 0:
    loadEnvFiles(conf.env0Files, nullSeparated = true, deleteAfterLoad = false)
  if conf.envFiles.len > 0:
    loadEnvFiles(conf.envFiles, nullSeparated = false, deleteAfterLoad = false)

  # Change to the specified working directory if provided.
  # This is needed when CodeTracer is launched via macOS 'open' command,
  # which starts the app with cwd=/ instead of the user's current directory.
  if conf.cwd.isSome:
    setCurrentDir(conf.cwd.get)

  # The commands that run under the licence renew it in the background when
  # due and warn in its warning band (`licence_renewal.nim`); none waits for it.
  if conf.cmd in {StartupCommand.noCommand, StartupCommand.replay,
                  StartupCommand.run, StartupCommand.record,
                  StartupCommand.`record-test`, StartupCommand.host}:
    licenceHousekeeping()

  case conf.cmd:
    of StartupCommand.install:
      let rootDir = when defined(ctDevTree):
          let gitTopLevelResult = getGitTopLevel(".")
          if gitTopLevelResult.isOk:
            gitTopLevelResult.value & "/"
          else:
            raise newException(
              ValueError,
              "no valid git root: " &
              gitTopLevelResult.error)
        else:
          codetracerPrefix & "/"

      let reporter = newInstallReporter(conf.installJson)
      var exitCode = 0

      when defined(macosx):
        let
          appDir = getAppDir()
          parentDir = appDir.parentDir
          inBundle = appDir.endsWith("/bin") and parentDir.endsWith("/MacOS")
          appLocation = if inBundle:
            # Skip over the Contents directory
            parentDir.parentDir.parentDir
          else:
            ctAppFilename()
          appLocationFile = appInstallFsLocationPath()

        try:
          createDir appLocationFile.parentDir
        except CatchableError as err:
          reporter.report(
            stepPath, statusFailed,
            "Failed to create directory for app location file: " & err.msg,
            fatal = true)
          quit 1

        try:
          writeFile appLocationFile, appLocation
        except CatchableError as err:
          reporter.report(
            stepPath, statusFailed,
            "Failed to create the app location file: " & err.msg, fatal = true)
          quit 1

      # Step 1: PATH setup (all platforms, non-privileged).
      if conf.installCtOnPath:
        reporter.report(stepPath, statusStarted, "Adding ct to PATH")
        let status = installCodetracerOnPath(codetracerExe)
        if status.isErr:
          reporter.report(
            stepPath, statusFailed,
            "Failed to install on PATH: " &
            status.error, fatal = true)
          quit 1
        reporter.report(stepPath, statusCompleted, "Added ct to PATH")
      else:
        reporter.report(stepPath, statusSkipped, "PATH setup skipped")

      # Step 2: Desktop file (Linux only, non-privileged).
      when defined(linux):
        if conf.installCtDesktopFile:
          reporter.report(stepDesktop, statusStarted, "Installing desktop file")
          let status = installCodetracerDesktopFile(
            codetracerPrefix, rootDir, codetracerExe)
          if status.isErr:
            # The steps after it don't need it, so they run all the same.
            reporter.report(stepDesktop, statusFailed, status.error)
            exitCode = 1
          else:
            reporter.report(
              stepDesktop, statusCompleted,
              "Desktop file installed")
        else:
          reporter.report(
            stepDesktop, statusSkipped,
            "Desktop file setup skipped")

        # Step 3: BPF capabilities (Linux only, requires sudo).
        if conf.installBpf:
          if isNixManagedBpf():
            reporter.report(
              stepBpf, statusSkipped,
              "BPF is managed by the Nix package")
          else:
            reporter.report(
              stepBpf, statusStarted,
              "Setting up BPF process monitoring")
            let bpfResult = installBpfSupport()
            if bpfResult.isErr:
              reporter.report(
                stepBpf, statusFailed,
                "BPF setup failed: " &
                bpfResult.error)
            else:
              reporter.report(
                stepBpf, statusCompleted,
                "BPF process monitoring set up")
        else:
          reporter.report(stepBpf, statusSkipped, "BPF setup skipped")

      # Step 4: Agent Harbor (all platforms, requires root for Linux).
      if conf.installAgentHarbor:
        agentHarborStep(reporter)
      else:
        reporter.report(
          stepAgentHarbor, statusSkipped,
          "Agent Harbor installation skipped")

      quit(exitCode)

    of StartupCommand.replay:
      # Replay-engine options (`--thread-sync-order`, `--os-simulation`) are
      # decided first, before a trace is resolved or a window opens: a bad
      # value is refused here, naming the flag or the variable that gave it.
      # A good one is published as its environment twin, which every process
      # between here and the replay engine inherits
      # (`trace/replay_backend_env.nim`).
      let publishedBackendOptions = publishReplayBackendOptions(
        [(ThreadSyncOrderFlag, conf.replayThreadSyncOrder),
         (OsSimulationFlag, conf.replayOsSimulation),
         (FollowRequestSpansFlag, conf.replayFollowRequestSpans)])
      # Resolve the effective new-trace policy:
      # CLI flags override the config setting.
      var replayPolicy =
        if conf.newTab: "tab"
        elif conf.newWindow: "window"
        else: "" # empty = defer to config/default
      if publishedBackendOptions and replayPolicy != "window":
        # Under "tab" (the default), an open CodeTracer window takes this
        # trace over through Electron's single-instance lock, and only the
        # argument list crosses over: that window's replay backend keeps the
        # environment it was started with, so the options would be dropped
        # without a word.  A replay that carries them opens its own window.
        if conf.newTab:
          errorMessage("note: --new-tab is ignored: an open window's " &
            "replay backend cannot take changed replay options, " &
            "so this replay opens a new window")
        replayPolicy = "window"
      replay(
        conf.lastTraceMatchingPattern,
        conf.replayRecordingId,
        conf.replayTraceFolder,
        replayInteractive,
        newTracePolicy = replayPolicy,
        inspect = conf.inspect,
        remoteDebuggingPort = conf.remoteDebuggingPort,
        remoteDebuggingPipe = conf.remoteDebuggingPipe,
      )
    of StartupCommand.noCommand:
      # When ct is launched with no subcommand, show the welcome screen.
      # (RV-1: the review launch moved out of here into
      # `StartupCommand.review` below — DeepReview is reached with
      # `ct review <PATH>`, never with a global option.)
      # Playwright launches the ct binary directly and passes the trace to
      # the Electron index process via CODETRACER_RECORDING_ID. In that case we
      # must not force --welcome-screen, or the renderer never enters replay
      # mode and GUI tests time out before the first real window.
      #
      # M-REC-6: env var renamed from ``CODETRACER_TRACE_ID`` to
      # ``CODETRACER_RECORDING_ID`` (UUIDv7 recording-id string).  Setting
      # both at once is a configuration error (the legacy name is gone,
      # not aliased): fail loudly rather than silently picking one.
      # Guard logic lives in ``recording_id_env`` so the launch path and
      # ``launch_env_var_test`` share a single source of truth.
      refuseLegacyRecordingIdEnv(proc (msg: string) = errorMessage(msg))
      var frontendArgs: seq[string] = @[]
      if getEnv("CODETRACER_RECORDING_ID", "").len == 0:
        frontendArgs.add("--welcome-screen")
      launchElectron(
        args = frontendArgs,
        inspect = conf.inspect,
        remoteDebuggingPort = conf.remoteDebuggingPort,
        remoteDebuggingPipe = conf.remoteDebuggingPipe)
    # of StartupCommand.ruby:
    #   runCompilerProcess(
    #     "ruby",
    #     conf.rubyArgs)
    # of StartupCommand.python:
    #   notSupportedCommand(conf.cmd)
    # of StartupCommand.lua:
    #   notSupportedCommand(conf.cmd)
    # of StartupCommand.nim:
    #   notSupportedCommand(conf.cmd)
    of StartupCommand.list:
      listCommand(conf.listTarget, conf.listFormat)
    of StartupCommand.print:
      let printOpts = PrintOptions(
        path: conf.printPath,
        filter: conf.printFilter.get(""),
        function: conf.printFunction.get(""),
        limit: conf.printLimit.get(0),
        format: conf.printFormat.get("text"),
        verify: conf.printVerify,
        follow: conf.printFollow,
      )
      runPrint(printOpts)
    of StartupCommand.help:
      displayHelp()
    of StartupCommand.console:
      # similar to replay
      notSupportedCommand($conf.cmd)
    of StartupCommand.host:
      hostCommand(
        conf.hostPort,
        conf.hostBind,
        conf.hostBackendSocketPort, conf.hostFrontendSocketPort,
        conf.hostFrontendSocketParameters, conf.hostTraceArg,
        conf.hostIdleTimeout,
        conf.hostTracePath,
        conf.hostManifestPath,
        conf.hostStorageBaseUrl,
        conf.hostStorageTenantId,
        conf.hostStorageToken,
        conf.hostStorageProtocol)
    of StartupCommand.`import`:
      importCommand(
        conf.importTraceZipPath,
        conf.importOutputPath)
    of StartupCommand.upload:
      # similar to replay/console
      uploadCommand(
        conf.uploadLastTraceMatchingPattern,
        conf.uploadRecordingId,
        conf.uploadTraceFolder,
        replayInteractive,
        conf.uploadOrg,
        conf.uploadToken,
        conf.uploadBaseUrl,
        conf.uploadNoPortable,
        conf.uploadNoSplitUpload,
        # M31 — forward the client-controlled omniscient-DB upload
        # mode (``--omniscient-db=off|on|lazy|pre-prepared``) into
        # the CS-M7 ``/finalize`` body.
        conf.uploadOmniscientDbMode,
        # AS-2 — the kind-neutral `--artifact <PATH>` selection, with
        # `--kind` for the cases the path cannot be classified on its own.
        conf.uploadArtifactPath,
        conf.uploadArtifactKind,
        # AS-3 — one encryption flag for every kind.
        conf.uploadEncrypt,
        conf.uploadPasswordStdin,
        conf.uploadPasswordFile,
        # AS-4 — one access-control flag for every kind.
        conf.uploadVisibility)
    of StartupCommand.download:
      downloadTraceCommand(conf.traceDownloadUrl,
        conf.downloadToken,
        conf.downloadBaseUrl,
        conf.downloadPasswordStdin,
        conf.downloadPasswordFile)
    of StartupCommand.login:
      loginCommand(conf.loginDefaultOrg, conf.loginBaseUrl,
        LicensingLoginOptions(issuer: conf.loginLicensingIssuer,
          clientId: conf.loginLicensingClientId,
          audience: conf.loginLicensingAudience,
          caFile: conf.loginLicensingCaFile,
          serverUrl: conf.loginLicensingServer))
    of StartupCommand.`set-default-org`:
      setDefaultOrg(conf.setDefaultOrgName)
    of StartupCommand.`get-default-org`:
      getDefaultOrg()
    of StartupCommand.activate:
      let rc = initRemoteConfig()
      activateCommand(rc,
        conf.activateToken.get(""),
        conf.activateBaseUrl.get(""))
    of StartupCommand.`check-license`:
      let rc = initRemoteConfig()
      checkLicenseCommand(rc,
        conf.checkLicenseToken.get(""),
        conf.checkLicenseBaseUrl.get(""))
    # of StartupCommand.cmdDelete:
    #   deleteTraceCommand(conf.traceId, conf.controlId)
    #   # eventually enable?
    #   # downloadCommand(conf.traceRegistryId)
    of StartupCommand.build:
      discard build(conf.buildProgramPath, conf.buildOutputPath,
                    recorderRequired = false)
    of StartupCommand.record:
      discard record(
        conf.recordLang, conf.recordOutputFolder,
        conf.recordExportFile, conf.recordStylusTrace,
        conf.recordAddress, conf.recordSocket, conf.recordBackend,
        conf.recordWithDiff,
        conf.recordStoreTraceFolderForPid,
        conf.recordUpload,
        conf.recordUseInterpose,
        conf.recordProgram, conf.recordArgs,
        server = conf.recordServer,
        portable = conf.recordPortable)
      # The recording is stored, and its diff, folder note and upload are done.
      if recordedProgramExitCode != 0:
        quit(exitCodeToQuitWith(recordedProgramExitCode))
    of StartupCommand.`record-test`:
      recordTest(
        conf.recordTestTestName, conf.recordTestPath,
        conf.recordTestLine, conf.recordTestColumn,
        conf.recordTestWithDiff, conf.recordTestStoreTraceFolderForPid)
    of StartupCommand.run:
      # Resolve the effective new-trace policy:
      # CLI flags override the config setting.
      let runPolicy =
        if conf.newTab: "tab"
        elif conf.newWindow: "window"
        else: "" # empty = defer to config/default
      run(conf.runTracePathOrId, conf.runArgs,
          newTracePolicy = runPolicy,
          uiSelection = uiSelection)
    of StartupCommand.remote:
      quit(runCtRemote(conf.remoteArgs))
    of StartupCommand.arb:
      case conf.arbCommand:
      of ArbCommand.noCommand:
        echo "No subcommand provded!"
        quit 1
      of ArbCommand.explorer:
        # Launch CodeTracer in arb explorer mode
        launchElectron(
          mode = ElectronLaunchMode.ArbExplorer,
          inspect = conf.inspect,
          remoteDebuggingPort = conf.remoteDebuggingPort,
          remoteDebuggingPipe = conf.remoteDebuggingPipe)
      of ArbCommand.record:
        discard recordStylus(conf.arbRecordTransaction)
      of ArbCommand.replay:
        replayStylus(conf.arbReplayTransaction)
      of ArbCommand.deploy:
        deployStylus()
      of ArbCommand.listRecentTx:
        let transactions = getTrackableTransactions()
        let res = Json.encode(transactions)
        echo res
    of StartupCommand.ci:
      let mclAuth = resolveMclAuth(
        cliToken = conf.ciToken,
        cliBaseUrl = conf.ciBaseUrl,
        cliOrg = conf.ciOrg,
        allowRunnerToken = conf.ciCommand in {
          CICommand.start, CICommand.attach, CICommand.exec,
          CICommand.finish, CICommand.run, CICommand.log,
          CICommand.status, CICommand.cancel,
        },
      )
      case conf.ciCommand:
      of CICommand.noCommand:
        echo "No CI subcommand specified. Use 'ct ci --help' for usage."
        quit(1)
      of CICommand.start:
        let token = resolveToken(conf.ciToken, allowRunnerToken = true)
        ciStartCommand(
          token, mclAuth.baseUrl,
          conf.ciStartRepo, conf.ciStartCommit,
          conf.ciStartBranch, conf.ciStartBaseCommit,
          conf.ciStartLabel,
          conf.ciStartMonitorProcesses,
          tenantId = mclAuth.org)
      of CICommand.attach:
        let token = resolveToken(conf.ciToken, allowRunnerToken = true)
        ciAttachCommand(token, mclAuth.baseUrl, conf.ciAttachRunId)
      of CICommand.exec:
        let token = resolveToken(conf.ciToken, allowRunnerToken = true)
        let exitCode = ciExecCommand(
          token, mclAuth.baseUrl,
          conf.ciExecProgram,
          conf.ciExecArgs, conf.ciExecRecord,
          conf.ciExecMonitorProcesses)
        if exitCode != 0:
          quit(exitCodeToQuitWith(exitCode))
      of CICommand.finish:
        let token = resolveToken(conf.ciToken, allowRunnerToken = true)
        ciFinishCommand(token, mclAuth.baseUrl, conf.ciFinishStatus)
      of CICommand.run:
        let token = resolveToken(conf.ciToken, allowRunnerToken = true)
        ciRunCommand(
          token, mclAuth.baseUrl,
          conf.ciRunRepo, conf.ciRunCommit,
          conf.ciRunBranch, conf.ciRunBaseCommit,
          conf.ciRunLabel,
          conf.ciRunMonitorProcesses,
          conf.ciRunRecord,
          conf.ciRunProgram, conf.ciRunArgs,
          tenantId = mclAuth.org)
      of CICommand.log:
        let token = resolveToken(conf.ciToken, allowRunnerToken = true)
        ciLogCommand(token, mclAuth.baseUrl, conf.ciLogMessage)
      of CICommand.status:
        let code = ciStatusCommand(mclAuth, conf.ciStatusRunId, conf.ciJson)
        if code != 0: quit(code)
      of CICommand.cancel:
        let code = ciCancelCommand(mclAuth, conf.ciCancelRunId, conf.ciJson)
        if code != 0: quit(code)
      of CICommand.whoami:
        let code = ciWhoamiCommand(mclAuth, conf.ciJson)
        if code != 0: quit(code)
      of CICommand.orgs:
        let code = ciOrgsCommand(mclAuth, conf.ciJson)
        if code != 0: quit(code)
      of CICommand.projects:
        let code = ciProjectsCommand(
          mclAuth, conf.ciProjectsAction, conf.ciProjectsTarget,
          conf.ciProjectsRepo, conf.ciProjectsName,
          conf.ciProjectsDefaultBranch, conf.ciProjectsCreateToken,
          conf.ciJson)
        if code != 0: quit(code)
      of CICommand.runs:
        let code = ciListRunsCommand(
          mclAuth, conf.ciRunsStatus, conf.ciRunsBranch, conf.ciRunsRepo,
          conf.ciRunsProject, conf.ciRunsSearch,
          conf.ciRunsPage, conf.ciRunsPageSize, conf.ciJson)
        if code != 0: quit(code)
      of CICommand.list:
        let code = ciListRunsCommand(
          mclAuth, conf.ciListStatus, conf.ciListBranch, conf.ciListRepo,
          conf.ciListProject, conf.ciListSearch,
          conf.ciListPage, conf.ciListPageSize, conf.ciJson)
        if code != 0: quit(code)
      of CICommand.logs:
        let code = ciLogsCommand(
          mclAuth, conf.ciLogsRunId, conf.ciLogsPid, conf.ciLogsStream,
          conf.ciLogsAfterSequence, conf.ciLogsLimit,
          conf.ciLogsFollow, conf.ciLogsRaw, conf.ciLogsStripAnsi,
          conf.ciJson)
        if code != 0: quit(code)
      of CICommand.processes:
        let code = ciProcessesCommand(
          mclAuth, conf.ciProcessesRunId, conf.ciProcessesPid,
          conf.ciProcessesMetrics, conf.ciProcessesEnv, conf.ciJson)
        if code != 0: quit(code)
      of CICommand.traces:
        let code = ciTracesCommand(mclAuth, conf.ciTracesRunId, conf.ciJson)
        if code != 0: quit(code)
      of CICommand.download:
        let code = ciDownloadCommand(
          mclAuth, conf.ciDownloadRunId, conf.ciDownloadTraceId,
          conf.ciDownloadOutput, conf.ciDownloadUrlOnly, conf.ciJson,
          force = conf.ciDownloadForce)
        if code != 0: quit(code)
      of CICommand.retry:
        let code = ciRetryCommand(mclAuth, conf.ciRetryRunId, conf.ciJson)
        if code != 0: quit(code)
      of CICommand.insights:
        let code = ciInsightsCommand(mclAuth, conf.ciInsightsProject, conf.ciJson)
        if code != 0: quit(code)
      of CICommand.token:
        let code = ciTokenCommand(
          mclAuth, conf.ciTokenAction, conf.ciTokenName,
          conf.ciTokenScopes, conf.ciTokenProject, conf.ciTokenId,
          conf.ciJson)
        if code != 0: quit(code)
    of StartupCommand.`index-diff`:
      indexDiff(conf.indexDiffTracePath)
    of StartupCommand.edit:
      let absPath = absolutePath(conf.editPath)
      if not fileExists(absPath) and not dirExists(absPath):
        errorMessage "Path does not exist: " & absPath
        quit(1)
      # Track folder in recent folders if it's a directory
      if dirExists(absPath):
        trace_index.addRecentFolder(absPath, test = false)
      launchElectron(
        args = @["edit", absPath],
        inspect = conf.inspect,
        remoteDebuggingPort = conf.remoteDebuggingPort,
        remoteDebuggingPipe = conf.remoteDebuggingPipe)
    of StartupCommand.review:
      # RV-1: `ct review <PATH>` replaces the retired `ct --deepreview <PATH>`.
      #
      # The decision of what the command line means is `planReviewCli`'s, so
      # this arm and the pre-confutils dispatcher in `codetracer.nim` cannot
      # disagree about it; only the *effect* differs, because launching
      # Electron is the one thing the raw dispatcher deliberately does not do.
      let plan = planReviewCli(@["review", conf.reviewPath])
      case plan.kind
      of rpkLaunch:
        let resolved = resolveReviewDatasetJson(plan.datasetPath)
        if resolved.error.len > 0:
          errorMessage resolved.error
          quit(1)
        # RV-6 — resolve the agent session the dataset names, if it names
        # one, *before* Electron starts.
        #
        # It happens here rather than in the renderer because reaching an
        # agent means spawning a stdio ACP child or speaking HTTP to Agent
        # Harbor, and `nim-acp`'s stdio transport does not exist on the
        # JavaScript backend the Electron main process is compiled to.  `ct`
        # is native, holds `nim-agents`, and is already the process that
        # decided which dataset to open.
        #
        # The dataset still carries only a *reference*: the transcript this
        # produces is a temporary file for this one window, never written
        # back into `review.json` (DeepReview-GUI.md §2.1, "by reference,
        # never by copy").  A dataset that names no session produces no file
        # and no argument, which is the ordinary case.
        var electronArgs = @["--deepreview", absolutePath(resolved.jsonPath)]
        let sessionRef = reviewSessionRefOfDataset(resolved.jsonPath)
        if hasSessionRef(sessionRef):
          # `resolveReviewSession` never raises and never answers with
          # silence: an unreachable agent, a pruned session or a missing
          # agent command all come back as an explicit state the panel
          # renders as such.  So a failure here must not stop the review
          # opening — the review is complete without its session.
          let sessionPath = writeResolvedReviewSession(
            resolveReviewSession(sessionRef))
          if sessionPath.len > 0:
            electronArgs.add "--review-session"
            electronArgs.add sessionPath
          else:
            # The one remaining way this whole path could go quiet: the
            # resolution succeeded (or failed explicitly) but the handoff file
            # could not be written, so the renderer gets no document and shows
            # the panel a dataset with *no* reference shows.  That would be the
            # "reads as the agent did nothing" state §2.1 forbids, arrived at
            # from the other side, so it is said out loud here rather than
            # swallowed.  It stays non-fatal: the review is complete without
            # its session.
            errorMessage "could not hand the agent session '" &
              sessionRef.sessionId & "' to the review window; the review " &
              "opens without it"
        launchElectron(
          args = electronArgs,
          inspect = conf.inspect,
          remoteDebuggingPort = conf.remoteDebuggingPort,
          remoteDebuggingPipe = conf.remoteDebuggingPipe)
      of rpkUsage:
        echo ReviewUsage
      of rpkError:
        errorMessage plan.message
        quit(1)
      of rpkCollect, rpkInspect:
        # Unreachable: `reviewNeedsRawDispatch` routes those verbs to the
        # dispatcher in `codetracer.nim` before confutils ever runs.
        errorMessage "internal: `ct review " & conf.reviewPath &
          "` should have been dispatched before argument parsing"
        quit(1)
    # of StartupCommand.host:
    #   host(
    #     conf.hostPort,
    #     conf.hostBackendSocketPort, conf.hostFrontendSocketPort,
    #     conf.hostFrontendSocketParameters, conf.hostTraceArg)
    # of StartupCommand.`import`:
    #   importCommand(conf.importTraceZipPath, conf.importOutputPath)
    # of StartupCommand.`import-db-trace`:
    #   discard importDbTrace(conf.importDbTracePath, NO_RECORDING_ID)
    # of StartupCommand.summary:
    #   replaySummary(conf.summaryTraceId, conf.summaryOutputFolder)
    # of StartupCommand.`report-bug`:
    #   sendBugReportAndLogsCommand(
    #     conf.title, conf.description,
    #     conf.pid, conf.confirmSend)
    of StartupCommand.electron:
      # Collect electron debug flags if provided
      var electronArgs: seq[string] = @[]
      if conf.inspect.isSome:
        electronArgs.add("--inspect=" & conf.inspect.get)
      if conf.remoteDebuggingPort.isSome:
        electronArgs.add(
          "--remote-debugging-port=" &
          conf.remoteDebuggingPort.get)
      # conf.electronAppArgs: command-specific restOfArgs (app arguments)
      wrapElectron(electronArgs, conf.electronAppArgs)
    of StartupCommand.`trace-metadata`:
      traceMetadata(
        conf.recordingMetadataIdArg, conf.traceMetadataPathArg,
        conf.traceMetadataProgramArg, conf.traceMetadataRecordPidArg,
        conf.traceMetadataRecent,
        conf.traceMetadataRecentFolders,
        conf.traceMetadataAddRecentFolder,
        conf.traceMetadataRecentLimit,
        conf.traceMetadataImportCt,
        conf.traceMetadataImportSource,
        conf.traceMetadataTest)
    of StartupCommand.start_backend:
      startBackend(conf.backendKind, conf.isStdio, conf.socketPath)
    of StartupCommand.trace:
      # P7.1: ``ct trace`` is the user-facing parent for graphics
      # stream extraction and portable export.  Each sub-subcommand
      # forwards to ``ct-mcr``; see ``trace/trace_forward.nim``.
      case conf.traceCommand
      of TraceCommand.noCommand:
        echo "ct trace: no subcommand specified. Try `ct trace extract-gfx --help` or `ct trace export --help`."
        quit(1)
      of TraceCommand.`extract-gfx`:
        quit(traceExtractGfxCommand(
          conf.traceExtractGfxPath,
          conf.traceExtractGfxOutputDir))
      of TraceCommand.`export`:
        quit(traceExportCommand(
          conf.traceExportPath,
          conf.traceExportOutput,
          conf.traceExportPortable))
      of TraceCommand.`omniscient-prep`:
        quit(traceOmniscientPrepCommand(
          conf.traceOmniscientPrepPath,
          conf.traceOmniscientPrepMode))
    of StartupCommand.`gfx-replay`:
      # P7.1: user-facing wrapper around ``ct_gfx_player``.  All
      # discovery + argument forwarding lives in ``gfx_replay.nim``.
      quit(gfxReplayCommand(
        conf.gfxReplayGfxStream,
        conf.gfxReplayHttp,
        conf.gfxReplayPort,
        conf.gfxReplayBackend))
    of StartupCommand.doctor:
      # P7.1: recorder readiness probe.  See ``doctor.nim``.
      #
      # ``ct doctor terminal`` (CodeTracer-TUI-Terminal-Adaptation.md §10.1):
      # the TERMINAL's report and glyph test card, which only the terminal
      # front-end can produce — it negotiates with the terminal it runs in.
      # ``terminal`` is reserved beside the language names, and the TUI
      # binary is EXEC'd (not spawned) because it needs this process's tty.
      if conf.doctorLanguage.toLowerAscii == "terminal":
        let tui = resolveTuiBinary("codetracer-tui")
        if tui.len == 0:
          echo "ct doctor terminal: codetracer-tui was not found; set " &
               "CODETRACER_TUI_BIN or build it with `just build-tui`"
          quit(1)
        execHandoff(tui, @["--capabilities", "--card"])
      quit(doctorCommand(conf.doctorLanguage))
    of StartupCommand.plugins:
      # Extensibility-Model.md §11.6.5: the Plugins pane's report from disk.
      quit(pluginsCommand(conf.pluginsAction))
    of StartupCommand.trust:
      # Workspace-Trust.md §2.3; refuses while `ctWorkspaceTrust` is off.
      quit(trustCommand(conf.trustArgs))
    of StartupCommand.extensions:
      # Dispatched directly in codetracer.nim with full argv; fallback here for confutils callers.
      let sub = if conf.extensionsAction.len > 0: @[conf.extensionsAction] else: @[]
      quit(extensionsCommand(sub))
    of StartupCommand.`ct-describe-commands`:
      # M7: emit the line-oriented description used by the launcher's
      # help-delegate algorithm. See spec §2.6.
      runCtDescribeCommands()
    of StartupCommand.`ct-help`:
      # M7: assemble + render the full ``ct --help`` screen.
      runCtHelp()
    of StartupCommand.completion:
      # `ct completion <shell>`: clispec's thin completion script, which
      # asks `ct __complete` for the candidates.  The description's closed
      # value set has already refused any other shell name; reaching the
      # refusal below means the description and `ctCompletionScript` are out
      # of step.
      let (ok, script) = ctCompletionScript(conf.completionShell, "ct")
      if not ok:
        stderr.writeLine("ct completion: unsupported shell '" &
          conf.completionShell & "' (expected one of: " &
          CtCompletionShells.join(", ") & ")")
        quit(2)
      stdout.write(script)
      stdout.flushFile()
      quit(QuitSuccess)
