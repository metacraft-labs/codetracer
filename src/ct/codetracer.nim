# Thank you, Lord and GOD Jesus!

import
  launch/[launch, help_delegate, ui_dispatch],
  agent_cli,
  cli/e2e_tests,
  ../ct_test/incremental_cli,
  ../ct_test/ct_test,
  ../ct_test/ct_test_delegate,
  codetracerconf, confutils/defs,
  review_cli,
  trace/[record_child_argv, replay_backend_env],
  version

# M4: Inline library path setup (replaces ct_wrapper.nim + ct_paths.json).
# Read CODETRACER_LD_LIBRARY_PATH and prepend to LD_LIBRARY_PATH so that
# Nix store libraries (SQLite, PCRE, etc.) are found at runtime.
when not defined(js):
  import std / os
  import shell_session_command   # `ct shell-session` (CodeTracer-Shell.md §7.2)
  # `splitCompletionLine` is the test confutils' loader uses to decide that a
  # line is a shell-completion request; see the completion stop below.
  import confutils/shell_completion

when not defined(js) and not defined(windows):
  block:
    # IMPORTANT: ct has Linux file capabilities (cap_bpf+cap_perfmon+
    # cap_dac_read_search — applied by scripts/build-once.sh).  When a
    # binary runs in glibc's secure-execution mode (any non-empty
    # capability set qualifies), the dynamic linker strips LD_LIBRARY_PATH
    # from environ before user code sees it (see `man ld.so` →
    # "Secure-execution mode").  As a result, getEnv("LD_LIBRARY_PATH")
    # here returns the empty string even when the calling shell exported
    # it explicitly, which used to silently drop the sibling-repo
    # additions baked in by scripts/detect-siblings.sh (notably the
    # codetracer-trace-format-nim path that wazero needs to dlopen
    # libcodetracer_trace_writer.so).
    #
    # We therefore re-export LD_LIBRARY_PATH from two env vars that are
    # NOT touched by the secure-execution scrub:
    #   * CODETRACER_LD_LIBRARY_PATH — Nix-store libs (SQLite, PCRE,
    #     OpenSSL, …) that the dev shell bakes in for ct itself.
    #   * CODETRACER_RECORDER_LD_LIBRARY_PATH — extra library directories
    #     that recorder subprocesses dlopen at runtime
    #     (trace-format-nim / trace-format-rust). detect-siblings.sh
    #     populates this var precisely so the LD_LIBRARY_PATH scrub does
    #     not strand wazero & friends.
    let ctLibPath = getEnv("CODETRACER_LD_LIBRARY_PATH")
    let recorderLibPath = getEnv("CODETRACER_RECORDER_LD_LIBRARY_PATH")
    let current = getEnv("LD_LIBRARY_PATH")
    var composed = ""
    proc appendSegment(composed: var string, segment: string) =
      if segment.len == 0: return
      if composed.len == 0:
        composed = segment
      else:
        composed = composed & ":" & segment
    appendSegment(composed, ctLibPath)
    appendSegment(composed, recorderLibPath)
    appendSegment(composed, current)
    if composed.len > 0:
      putEnv("LD_LIBRARY_PATH", composed)

when not defined(js):
  proc handoffReplayArgs(scan: UiScan; args: seq[string]): seq[string] =
    ## `ct replay`'s replay-engine options on a `--ui=tui|gpui|webui` handoff.
    ## The other front-ends have no slot for `--thread-sync-order` or
    ## `--os-simulation` and refuse them as unknown, but they reach the
    ## replay engine through processes that inherit the environment, exactly
    ## as Electron does.  So the options are claimed here, decided, and
    ## published as their twins (a bad value exits 1 before the handoff),
    ## and the front-end gets the rest of the argument list.
    if scan.command != "replay":
      return args
    let claim = claimReplayBackendOptions(args)
    discard publishReplayBackendOptions(claim.given)
    claim.rest

try:
  # PLAT-1 (`codetracer-specs/CLI/ct/ui-selection.md`).  `uiCleanArgs` is what
  # confutils will parse -- argv with `--ui` and `--headless` taken out --
  # and `uiSelectionValue` is the front-end the line resolved to, which
  # `ct run` needs because it presents a session only AFTER it has recorded
  # one.  Declared out here because the `when` below is where they are filled
  # in and the `CodetracerConf.load` call below is where they are used.
  var uiCleanArgs: seq[string] = @[]
  var uiSelectionValue = ""

  when not defined(js):
    let args = commandLineParams()

    # A shell completion script's request, `ct __complete <shell> <words...>`
    # (the scripts `ct completion <shell>` prints run it on every Tab), is
    # answered by clispec's engine from ct's command-line description and
    # ends here, BEFORE the `--ui` prologue and every hand-written dispatch
    # below.  Those read the words of the line as a command to run: the
    # prologue would refuse `--ui=bogus` (exit 2) or hand the line to
    # another front-end, `review`/`agent`/`test`/`shell-session` would run
    # their own CLIs, and the `record ... --` split would probe the line.
    # The words of a completion request are a half-typed command line and
    # must never run anything, so nothing may look at them first.
    if ctAnswerCompletionRequest(args):
      quit(QuitSuccess)

    # THE `--ui` PROLOGUE, AND IT IS FIRST ON PURPOSE.
    #
    # ui-selection.md §3.1: "the `--ui` decision is taken in the
    # argument-parsing prologue, before any window, engine, trace or
    # configuration file is touched", and "this is the one place a naive
    # implementation goes wrong, and it will not announce itself: an `--ui`
    # check placed after configuration loading still *works*."  So it is the
    # first statement of this block rather than a case inside `runInitial`,
    # and PLAT-1's verification gate is a BENCHMARK over the resulting handoff
    # (`src/frontend/tui/benchmarks/tui_benchmarks.nim`,
    # `tui/ui-flag-handoff-overhead`) rather than a review note.
    #
    # The configuration layer of §5 is read here too, and only when the flag
    # and `CODETRACER_UI` have both declined to answer -- so `ct replay
    # --ui=tui <trace>`, the invocation the gate measures, still touches no
    # file.  `ui_dispatch.configuredUiValue` reads ONE key and has no other
    # effect; `common/config.loadConfig` would create directories and rewrite
    # the user's file, which is not something a question may do.
    block uiPrologue:
      let scan = scanUiArgs(args)
      let envUi = getEnv(UiEnvVar, "")
      let configUi =
        if uiNeedsConfig(scan, envUi): configuredUiValue() else: ""
      let plan = planUiSelection(args, envUi, configUi)
      case plan.kind
      of upkUsageError:
        # §4.2: never guessed at, never silently defaulted.  One line on
        # stderr and exit 2, which is what every other usage error in this
        # product does.
        stderr.writeLine(plan.message)
        quit(2)
      of upkHandoff:
        # PLAT-20: `resolveHandoffBinary` rather than `resolveTuiBinary`,
        # because there are two component front-ends now and the dispatch
        # belongs beside the search order rather than here.
        let binary = resolveHandoffBinary(plan)
        if binary.len == 0:
          let envVar = case plan.frontEnd
                       of uiGpui: gpuiBinaryEnvVar
                       of uiZgui: zguiBinaryEnvVar
                       else: tuiBinaryEnvVar
          stderr.writeLine(
            "ct: '--ui=" & $plan.frontEnd & "' needs the '" &
            plan.componentName & "' component and it is not installed; " &
            "install it, or set " & envVar & " to its binary")
          quit(2)
        execHandoff(binary, handoffReplayArgs(scan, plan.handoffArgs))
      of upkRewrite:
        # §7.3: `--ui=webui` must not become a SECOND implementation of
        # hosting.  It is not one: the argv is rewritten into `ct host`'s and
        # falls through to the same confutils parse and the same
        # `hostCommand`.
        uiCleanArgs = handoffReplayArgs(scan, plan.rewrittenArgs)
        uiSelectionValue = $plan.frontEnd
      of upkInProcess:
        uiCleanArgs = plan.ctArgs
        uiSelectionValue = $plan.frontEnd

    if args.len > 0 and args[0] == "test":
      # M18: `ct test --incremental ...` performs standalone trace-based
      # incremental test selection (record a baseline, decide skip-vs-rerun)
      # WITHOUT reprobuild, reusing the proven engine vendored under src/ct_test.
      # The existing `ct test e2e ...` reprobuild-HCR surface is unchanged: only
      # the explicit `--incremental` token is intercepted here.
      let testArgs = args[1 .. ^1]
      if testArgs.len > 0 and testArgs[0] == "--incremental":
        quit(runIncremental(testArgs[1 .. ^1]))
      # M2 / Amendment A-2: `ct test discover` and `ct test run` are the
      # cross-language ct_test surface (TestCatalog v1 discovery over the
      # provider registry, plus the partitioned parallel runner). The engine
      # already lived under src/ct_test but was reachable only through the
      # standalone `ct-test` binary's `isMainModule` block; route the two
      # implemented verbs here so `ct test …` exposes them too.
      #
      # Ordering matters: this dispatch sits AFTER the `--incremental`
      # interception and BEFORE the `runE2eTestCli` fallback, and it triggers
      # only on the two literal verbs, so `ct test --incremental …` and
      # `ct test e2e …` keep their existing behaviour byte for byte.
      # `runCtTestCli` wants the full vector including the leading "test".
      # `verify` (CTC-3f) joined them: `ct test verify --staged` is the line a
      # project puts in its pre-commit hook.
      #
      # CTC-3i: `run` is NOT executed here on a refc build (which every
      # shipped `ct` is): the parallel runner is unsafe under refc's
      # per-thread heaps. It is handed to the ORC-built `ct-test` that every
      # package installs beside `ct`, found by `locateCtTest` (beside this
      # executable's real path, then the install's `tools/`, then PATH). The
      # argument vector `ct-test` expects is `test run …` — `args` exactly —
      # and `execHandoff` replaces this process on POSIX (spawns and forwards
      # the exit status on Windows), so the environment, working directory,
      # standard streams and exit code are `ct-test`'s own and the
      # certificate is the one `ct-test` issues. When nothing is found,
      # `runCtTestCli` refuses and names the places tried.
      when not defined(gcOrc) and not defined(gcArc):
        if testArgs.len > 0 and testArgs[0] == "run":
          let delegate = locateCtTest()
          if delegate.found.len > 0:
            execHandoff(delegate.found, args)
      if testArgs.len > 0 and testArgs[0] in ["discover", "run", "verify"]:
        quit(runCtTestCli(args))
      quit(runE2eTestCli(testArgs))

    # M7 / M8: the help-delegate ``ct-complete`` / ``ct-completions``
    # subcommands take *raw* arguments that may legitimately start
    # with a single or double dash (e.g. ``ct-complete shell --b`` --
    # the user is mid-typing a flag for the ``shell`` subcommand).
    # confutils would otherwise try to parse those tokens as flags
    # for ``ct`` itself and reject them with "Unrecognized option".
    # We intercept the dispatch *before* confutils sees argv so the
    # raw argument list reaches the help-delegate intact.
    # RV-1: `ct --deepreview <PATH>` is RETIRED, not renamed.  The option is
    # gone from `CodetracerConf`, so confutils would reject it with a bare
    # "Unrecognized option 'deepreview'" that names no replacement; the
    # milestone requires the diagnostic to be produced deliberately and to
    # name `ct review`.  Checked here, ahead of every other dispatch, so the
    # answer is the same whatever else the line contains.
    block:
      let retired = retiredDeepReviewArgIndex(args)
      if retired >= 0:
        stderr.writeLine(retiredDeepReviewMessage())
        quit(QuitFailure)

    if args.len > 0:
      case args[0]
      of "review":
        # `ct review collect …` / `ct review inspect …` carry flags that are
        # not ct's own (--repo, --diff-file, --preset, …), so they are
        # dispatched before confutils sees argv, exactly as `ct-complete` and
        # `ct record --` are.  The plain `ct review <PATH>` launch form is
        # left to confutils on purpose — see `review_cli`'s module header.
        if reviewNeedsRawDispatch(args):
          quit(runReviewCli(args))
      of "agent":
        # RV-7: the whole `ct agent` group is intercepted here, for the same
        # confutils limitation `review` is intercepted for — every verb of it
        # carries options ct itself does not declare, and confutils rejects
        # any dash-prefixed token it does not recognise.  `runAgentCli` puts
        # the notification on stdout and diagnostics on stderr, because a hook
        # pipes the former into `jq`.
        let dispatch = dispatchAgentEvidenceCli(args)
        if dispatch.handled:
          if dispatch.errorOutput.len > 0:
            stderr.writeLine(dispatch.errorOutput)
          if dispatch.output.len > 0:
            echo dispatch.output
          quit(dispatch.exitCode)
      of "ct-complete":
        runCtComplete(args[1 .. ^1])
        quit(QuitSuccess)
      of "ct-completions":
        let shell = if args.len >= 2: args[1] else: ""
        runCtCompletions(shell)
        quit(QuitSuccess)
      of "shell-session":
        # CodeTracer-Shell.md §7.2: the desktop's Shell pane's session on
        # stdio. Internal, and before confutils for the same reason as
        # `ct-complete`: its `--` arguments are the shell's, not ct's.
        quit(runShellSessionCommand(args[1 .. ^1]))
      else:
        discard

  # `ct record` launches ANOTHER program, and that program's flags are not
  # ct's.  confutils parses every dash-prefixed token it sees, so before this
  # split `ct record php -S localhost:8000 -t public/` -- the canonical PHP
  # dev-server command -- died with "Unrecognized option 'S'".  The silent
  # case was worse: a child flag colliding with one of ct's own was ACCEPTED,
  # so `ct record php --version` printed CodeTracer's version, recorded
  # nothing, and exited 0.
  #
  # `{.restOfArgs.}` is the natural fix and cannot be used: confutils rejects
  # it in any command that also declares flags (see the note on `recordArgs`
  # in codetracerconf.nim).  So POSIX `--` is honoured here instead, before
  # confutils sees argv -- the same interception `ct-complete` above uses for
  # the same reason.  Everything right of the first `--` is the child's,
  # verbatim.  Left of it is ct's -- and possibly the program itself:
  #
  #   ct record -- prog a b     the program is the first word after `--`;
  #   ct record prog -- a b     the program was named before `--`, and
  #                             everything after it is its arguments.
  #
  # Until 2026-10-01 the second form took `a` as the program and dropped
  # `prog`.  Which form a line is cannot be told from the tokens alone (a ct
  # flag may take a value), so confutils decides: `record_child_argv.nim`
  # says how, and why its program slot goes right after `record` rather than
  # at the end of the line.
  var childArgs: seq[string] = @[]
  var childAfterSeparator = false
  # `ctArgv` is what confutils parses.  It defaults to the real argv so the
  # no-`--` path behaves exactly as before; only a `record ... -- ...` line
  # trims it.  (`cmdLine` defaults to `commandLineParams()`, so it must never
  # be passed an empty seq -- that would parse nothing at all.)
  var ctArgv: seq[string] = @[]
  let ctVersion = "CodeTracer version: " & version.CodeTracerVersionStr & (
      when defined(debug): "(debug)" else: "")
  # TODO: When confutils gets updated with nim 2 make sure to improve on the copyright banner, as newer versions
  # support having prefix and postfix banners. The banner here is only a prefix banner
  const ctBanner = "CodeTracer - the user-friendly time-travelling debugger"
  when not defined(js):
    # `uiCleanArgs` rather than `commandLineParams()`: the `--ui` prologue has
    # already taken `--ui` (and `--headless`) out, and for `--ui=webui` it has
    # rewritten the line into `ct host`'s.  When neither applies it IS
    # `commandLineParams()`, element for element, so the no-`--ui` path
    # behaves exactly as before.
    ctArgv = uiCleanArgs
    # A shell-completion request (`COMP_LINE` set, the protocol confutils
    # answers) ends here: codetracer-pm `spec/CLI/ct/README.md`, "Shell
    # completion (`COMP_LINE`)".  confutils' loader prints the candidates and
    # then RETURNS a configuration it never parsed (`cmd = noCommand`), so
    # nothing after it may read that configuration.  Until 2026-11-15 the
    # `record ... --` split below did: its probes and its own resolution read
    # `recordArgs` / `recordProgram`, fields of the `record` branch, and a
    # completion of a `ct record -- prog` line died with a FieldDefect after
    # printing the candidates (codetracer-pm issues/2026-11-15-ct-record-
    # separator-with-comp-line-set-crashes-with-a-fielddefect.md).  Any other
    # line went on to launch the default command.  The loader is asked once,
    # with the same condition it tests itself, and ct exits 0.
    if splitCompletionLine().len > 0:
      discard CodetracerConf.load(
        version = ctVersion, copyrightBanner = ctBanner, cmdLine = ctArgv)
      quit(QuitSuccess)
    let sep = ctArgv.find("--")
    if sep >= 0 and ctArgv.len > 0 and ctArgv[0] == "record":
      let ownHalf = ctArgv[0 ..< sep]
      childAfterSeparator = true
      childArgs = ctArgv[sep + 1 .. ^1]
      # An option that ends ct's half (`ct record --lang -- prog`) has no
      # value; say so by name instead of letting the parse drop it.
      let missing = recordOptionMissingValue(ownHalf,
        proc (line: seq[string]): RecordProbe =
          try:
            let probed = CodetracerConf.load(
              version = ctVersion, copyrightBanner = ctBanner,
              cmdLine = line, printUsage = false, quitOnFailure = false)
            RecordProbe(parsed: true, args: probed.recordArgs)
          except ConfigurationError as e:
            # A refusal for the missing value of the option the line ends
            # with answers the probe's question as a parse would: that
            # option is waiting for its value.  (confutils 3bf016c dropped
            # the option and parsed the line; the parser ct keeps since
            # CS-M10 refuses it.)
            RecordProbe(parsed: e.kind == cekMissingValue))
      if missing.len > 0:
        stderr.writeLine(recordMissingValueError(missing))
        quit(1)
      ctArgv = recordParserLine(ownHalf)

  var conf = CodetracerConf.load(
    version = ctVersion,
    copyrightBanner = ctBanner,
    cmdLine = ctArgv
  )
  if childAfterSeparator:
    let split = resolveRecordChild(conf.recordProgram, conf.recordArgs,
                                   childArgs)
    if split.error.len > 0:
      stderr.writeLine(split.error)
      quit(1)
    conf.recordProgram = split.program
    conf.recordArgs = split.args
  customValidateConfig(conf)
  runInitial(conf, uiSelectionValue)
except CatchableError as ex:
  # An unhandled exception is a failure and has to be reported as one.
  #
  # This handler is the last statement in the module, so control fell off the
  # end of it and the process exited **0**. Every consumer that checks `$?`
  # — the ci/test/*.sh gates, `src/ct_incremental_adapter.nim:61`, and any
  # shell wrapper — therefore read a crash as success. `ct replay <folder>`
  # with no recording, for instance, raises IOError from
  # `src/ct/trace/storage_and_import.nim` and still exited 0.
  #
  # The diagnostic also moves to stderr: `ct list --format json`,
  # `ct install --json` and `ct agent` all have machine-readable stdout, and
  # echoing a stack trace into it corrupted the payload while claiming
  # success.
  #
  # This is the same idiom already used at :103-104 above, in every handler
  # in the sibling `db_backend_record.nim`, and described in
  # `src/ct/trace/record.nim:268-274`, which fixed this exact bug class one
  # level down for `ct record`.
  stderr.writeLine("Error: Unhandled exception")
  stderr.writeLine(getStackTrace(ex))
  stderr.writeLine("Unhandled " & ex.msg)
  quit(QuitFailure)
