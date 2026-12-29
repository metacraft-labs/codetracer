## test_support/lane_batch.nim — the file boundaries inside a BATCH program:
## several test files of one lane directory compiled into one executable.
##
## ## Why batches exist
##
## A TUI test file costs 1.5 to 6 minutes, and almost all of it is Nim's front
## end analysing the same module graph again: one program per file means the
## graph (the TUI app, the ViewModel, isonim, isonim-tui, the backend clients)
## is semantically checked and code-generated once per FILE. A shared nimcache
## does not help, because it only saves the C compile, which is not the cost
## (codetracer-pm issues/2026-11-17-tui-nim-test-files-each-recompile-the-
## whole-module-graph.md measured both at 3386 s and 3434 s for 19 files).
## Nim has no usable incremental mode for this code base, so the graph is
## analysed once per batch instead: `ci/lib/run-nim-test-lane.sh` generates a
## main module that imports the batch's test files in order, with one tiny
## boundary module before each, and compiles that once.
##
## ## What a boundary does
##
## Nim initialises modules in import order, and a test file's cases run while
## its module initialises. So the boundary module imported just before a test
## file runs just before that file's cases — and before any product module the
## file is the first to import. `laneBatchFileBegin` there:
##
##   * closes the previous file: prints its END marker with the
##     `programResult` its cases left (std/unittest sets it to 1 on a failed
##     case; several suites here set it from their own helpers), then resets
##     it to 0 so the next file starts clean;
##   * puts the process back the way the first file found it: the
##     environment (a variable a suite set, changed or removed and did not
##     restore) and the working directory, as they stood when the batch
##     reached its first file, after the modules every test program starts
##     with had initialised. As programs of their own, the next file would
##     never have seen them;
##   * gives the next file the per-file roots the lane created for it
##     (`CODETRACER_HOME`, the XDG roots, the native layout directory, the
##     plugin fixtures' scratch when the lane gives each file one), the same
##     directories the one-program-per-file path exports, so a suite that
##     docks a pane or writes a config does not hand its state to the next;
##   * gives it fresh per-process private directories: `state_isolation`
##     points `AH_HOME` and the test-certificate directories into a private
##     root made once per PROCESS, so each file gets a directory of its own
##     under that root instead of the one the first file used;
##   * cancels an alarm the previous file left pending (`alarm(0)`): a
##     watchdog a suite armed and did not disarm would otherwise fire inside
##     the next file, which as a program of its own never had it;
##   * arms the lane's per-file time bound (`CT_LANE_BATCH_FILE_TIMEOUT`, the
##     runner's `CT_LANE_TIMEOUT`): a watchdog thread prints
##     `##CT-LANE-FILE-TIMEOUT` and stops the program and everything it
##     started when a file runs longer (SIGTERM to the group, as `timeout`
##     sends to a program of its own, then SIGKILL after a short grace), so
##     one hung file costs its own bound and not the whole batch's.
##     The final boundary arms one more bound for the program's teardown;
##   * prints the next file's BEGIN marker.
##
## What a boundary cannot reset is a module's own state: a module two files
## import is initialised once, by the first, so its globals (a memoised
## lookup, a counter, a path read from the environment at start-up) carry
## over to the second, while a variable such a module puts in the
## environment when it initialises is put back with the rest, so the second
## file does not see it. The files of one directory are written against the
## same modules. A suite that depends on such a value being fresh gives a
## result in a batch that differs from its result as a program of its own
## (`CT_LANE_BATCH=0`); it says `## ct-lane: own-process — <reason>` and
## gets a program of its own.
##
## The final boundary (`laneBatchFinish`) closes the last file and records
## that the batch reached its end. If the process ends any other way — a
## `quit` inside a file, an unhandled exception, a signal — the exit hook (or
## nothing at all, for a signal) leaves a file open or marked ABORTED, and the
## runner reports that file as crashed and compiles the files the batch never
## reached as a new batch. (std/unittest's `require` quits the process when it
## fails, so a missing fixture behind a `require` ends a batch this way.)
##
## The markers are lines of their own on stdout:
##
##     ##CT-LANE-FILE-BEGIN <path>
##     ##CT-LANE-FILE-END rc=<n> <path>
##     ##CT-LANE-FILE-ABORTED <path>
##     ##CT-LANE-FILE-TIMEOUT
##     ##CT-LANE-BATCH-COMPLETE
##
## stdout is made unbuffered when this module initialises (it is the batch's
## first import), so a marker can never be overtaken by a line written to
## stderr, or by a child process writing to the inherited descriptor, after
## it.

when not defined(js) and not defined(emscripten):
  import std/[os, exitprocs, posix, strutils, tables]
  when compileOption("threads"):
    import std/[atomics, monotimes]

  const
    HomeRootVar = "CT_LANE_BATCH_HOME_ROOT"
      ## The lane's per-file `CODETRACER_HOME` root: `<root>/<name>` and its
      ## `.xdg-data` / `.xdg-config` siblings, created by the runner.
    PluginScratchRootVar = "CT_LANE_BATCH_PLUGIN_SCRATCH_ROOT"
      ## Set when the lane gives each file its own `CT_PLUGIN_TEST_SCRATCH`
      ## (`<root>/<name>.plugin-scratch`, created by the runner).
    FileTimeoutVar = "CT_LANE_BATCH_FILE_TIMEOUT"
      ## Seconds one file may run (the lane's `CT_LANE_TIMEOUT`); 0 or unset:
      ## no per-file bound.
    PrivateVars = ["AH_HOME", "TEST_CERTIFICATES_DIR",
                   "TEST_CERTIFICATES_SYSTEM_DIR"]
      ## What `state_isolation` points into its per-process private root.
    StateRootVar = "CT_LANE_BATCH_STATE_ROOT"
      ## The lane's per-file layout-directory root (`<root>/<name>` and
      ## `<root>/<name>.xdg-state`); empty when the caller chose its own
      ## `CODETRACER_TUI_LAYOUT_DIR`, which then stays in place, as it does
      ## for a one-file program.

  var
    currentPath = ""
    anyFailed = false
    finished = false
    haveBase = false
    baseEnv: Table[string, string]
      ## The environment the first file started with.
    baseDir = ""
      ## The working directory the first file started in.

  when compileOption("threads"):
    var
      fileDeadline: Atomic[int64]
        ## When the current file's (or the teardown's) time is up, in the
        ## monotonic clock's ticks (ns), so a wall-clock step cannot move it;
        ## 0: nothing is bounded.
      watchdog: Thread[void]
      watchdogStarted = false
      timedOut: Atomic[bool]
        ## Set by the watchdog when a bound ran out: the file it ended is
        ## over, even if it finishes during the grace before the SIGKILL.

    proc watch() {.thread.} =
      # Polls rather than sleeping until the deadline, because each boundary
      # moves the deadline. It writes with write(2), not through `stdout`: it
      # runs beside the file's own thread.
      #
      # Then it signals its PROCESS GROUP, as `timeout` does for a program of
      # its own: a hung suite is usually waiting on a child (a DAP server, a
      # recorder, a pty program), and that child must not outlive the file
      # into the next batch or past the lane. First SIGTERM, which `timeout`
      # sends, so a child that cleans up on it (a recorder, a server's
      # socket) gets to; this program ignores it, to stay alive for the
      # second step. After `TermGraceSeconds`, SIGKILL for whatever is left,
      # this program included. This is safe because the bound is armed only
      # when the runner set `CT_LANE_BATCH_FILE_TIMEOUT`, and the runner
      # always starts the batch under `timeout`, which leads a process group
      # of its own: the group is the batch and what it started, never the
      # runner. The batch therefore ends by SIGKILL (status 137); the runner
      # scores the file 124, the status a program of its own gets from
      # `timeout`. `exitnow` is the fallback if the kill is refused; no exit
      # procedure of a suite stuck in its own code runs either way.
      const
        msg = "\n##CT-LANE-FILE-TIMEOUT\n"
        TermGraceSeconds = 5
      while true:
        sleep(1000)
        let d = fileDeadline.load()
        if d > 0 and getMonoTime().ticks >= d:
          timedOut.store(true)
          discard posix.write(1, msg.cstring, msg.len)
          # sigaction rather than signal(): posix.signal's return type differs
          # between Nim versions, and `discard` of a void call does not compile.
          var ignoreTerm: Sigaction
          ignoreTerm.sa_handler = SIG_IGN
          discard sigemptyset(ignoreTerm.sa_mask)
          discard posix.sigaction(SIGTERM, ignoreTerm, nil)
          discard posix.kill(0, SIGTERM)
          sleep(TermGraceSeconds * 1000)
          discard posix.kill(0, SIGKILL)
          exitnow(124)

  proc armFileBound() =
    when compileOption("threads"):
      var limit = 0
      try:
        limit = parseInt(getEnv(FileTimeoutVar, "0"))
      except ValueError:
        limit = 0
      if limit <= 0:
        return
      fileDeadline.store(getMonoTime().ticks + int64(limit) * 1_000_000_000)
      if not watchdogStarted:
        watchdogStarted = true
        createThread(watchdog, watch)

  proc disarmFileBound() =
    when compileOption("threads"):
      fileDeadline.store(0)

  proc marker(line: string) =
    # The leading newline puts the marker at the start of a line even when a
    # case (or a child it started) left a partial line behind.
    stdout.write("\n" & line & "\n")
    flushFile(stdout)

  proc recordBase() =
    # Taken at the first boundary, not when this module initialises: the
    # modules every test program starts with (`state_isolation`) set their
    # variables between the two, and they belong to every file.
    for k, v in envPairs():
      baseEnv[k] = v
    baseDir = getCurrentDir()
    haveBase = true

  proc restoreBase() =
    var extra: seq[string]
    for k, _ in envPairs():
      if k notin baseEnv:
        extra.add(k)
    for k in extra:
      delEnv(k)
    for k, v in baseEnv:
      putEnv(k, v)
    # The directory the batch started in is the lane's (the checkout). If it
    # cannot be entered again, the OSError ends the batch here, between two
    # files, and the runner compiles the files it never reached as a new
    # batch: never a file that runs somewhere it would not have.
    if getCurrentDir() != baseDir:
      setCurrentDir(baseDir)

  proc privateDirsFor(name: string) =
    # `state_isolation`'s private root is `<tmp>/ct-test-state-<pid>`; a
    # variable the base environment points under it is moved to the same
    # place under `<root>/lane-file-<name>`, created where the original was.
    let root = getTempDir() / ("ct-test-state-" & $getCurrentProcessId())
    for v in PrivateVars:
      let base = baseEnv.getOrDefault(v)
      if base.len > 0 and base.startsWith(root & DirSep):
        let moved = root / ("lane-file-" & name) / base.substr(root.len + 1)
        if dirExists(base):
          createDir(moved)
        putEnv(v, moved)

  proc holdIfTimedOut() =
    # A file that ran out of time and then finished inside the watchdog's
    # grace must not end, and the program must not move on to the next
    # file: it waits here for the SIGKILL, as a program of its own would
    # already be dead.
    when compileOption("threads"):
      while timedOut.load():
        sleep(1000)

  proc closeCurrent() =
    holdIfTimedOut()
    if currentPath.len == 0:
      return
    let rc = getProgramResult()
    if rc != 0:
      anyFailed = true
    marker("##CT-LANE-FILE-END rc=" & $rc & " " & currentPath)
    setProgramResult(0)
    currentPath = ""

  proc laneBatchFileBegin*(path, name: string) =
    ## Called by the boundary module the runner generates before the test
    ## file `path` (as the lane names it); `name` is its module name, the key
    ## of its per-file directories.
    closeCurrent()
    disarmFileBound()
    # A pending alarm is the previous file's (see the header).
    discard posix.alarm(0)
    if haveBase:
      restoreBase()
    else:
      recordBase()
    privateDirsFor(name)
    let home = getEnv(HomeRootVar)
    if home.len > 0:
      putEnv("CODETRACER_HOME", home / name)
      putEnv("XDG_DATA_HOME", home / (name & ".xdg-data"))
      putEnv("XDG_CONFIG_HOME", home / (name & ".xdg-config"))
    let state = getEnv(StateRootVar)
    if state.len > 0:
      putEnv("CODETRACER_TUI_LAYOUT_DIR", state / name)
      putEnv("XDG_STATE_HOME", state / (name & ".xdg-state"))
    let scratch = getEnv(PluginScratchRootVar)
    if scratch.len > 0:
      putEnv("CT_PLUGIN_TEST_SCRATCH", scratch / (name & ".plugin-scratch"))
    currentPath = path
    marker("##CT-LANE-FILE-BEGIN " & path)
    armFileBound()

  proc laneBatchFinish*() =
    ## Called by the last boundary module, after the last test file.
    closeCurrent()
    # Teardown (the exit procedures, joins and destructors after the last
    # file) gets one more per-file bound, not the batch's whole backstop: a
    # hang there is stopped too, and its status is then not the one the
    # files' results imply, so the runner runs the files one by one.
    armFileBound()
    finished = true
    # The program's exit status, set HERE and not in an exit procedure: the
    # status is fixed by the time those run (they run inside exit(3)), so a
    # `setProgramResult` there is lost. 1 when a file failed, 0 when none
    # did; the runner treats any other status, once every file has ended, as
    # a failure after the last file that no file's section explains.
    setProgramResult(if anyFailed: 1 else: 0)
    marker("##CT-LANE-BATCH-COMPLETE")

  proc atExit() {.noconv.} =
    holdIfTimedOut()
    # Registered first, so it runs LAST (exit procedures run in reverse
    # order of registration), after anything a suite or std/unittest added.
    if not finished and currentPath.len > 0:
      # The process is ending inside a file: a `quit`, or an exception that
      # escaped the file's top level. That file did not finish.
      # The exit status is already the one the file ended the process with;
      # the runner scores the file from it (and never as a pass).
      marker("##CT-LANE-FILE-ABORTED " & currentPath)
      currentPath = ""

  setStdIoUnbuffered()
  addExitProc(atExit)
