## viewmodels/build_vm.nim
##
## BuildVM — ViewModel for the Build panel.
##
## Holds reactive state for:
## - The list of rendered output lines (``BuildOutputLine`` seq) — both
##   stdout and stderr, optionally tagged with a parsed source location
##   so the view can render them as clickable jump targets.
## - The list of structured build errors (``BuildErrorLine`` seq) used
##   by the legacy Errors panel.
## - The list of problems (``BuildProblemLine`` seq) consumed by the
##   Problems panel.
## - The current build command (``command``), the active running flag
##   (``running``), the exit code from the last completed build
##   (``code``), the auto-scroll preference (``autoScroll``), and the
##   build start timestamp (``buildStartTime``).
##
## Derives:
## - ``status``: ``bsRunning`` while a build is in progress, ``bsFailed``
##   when the last build returned a non-zero exit code with output
##   present, ``bsSucceeded`` when the last build returned zero with
##   output present, and ``bsIdle`` otherwise.
##
## The VM has no auto-load effect: the legacy ``BuildComponent`` event
## handlers (``onBuildCommand`` / ``onBuildStdout`` / ``onBuildStderr``
## / ``onBuildCode``) feed the VM via the ``setCommand`` / ``appendLine``
## / ``setCode`` actions.  Mirrors the contract of the
## ``TerminalOutputVM``: events arrive through the legacy mediator
## subscriptions; the VM is a platform-neutral facade so headless tests
## under ``src/tests/gui/tests/views/isonim_views_test.nim`` can drive
## the full reactive flow without needing the JS-only ANSI splitter.
##
## Usage::
##
##   let vm = createBuildVM(store)
##   vm.setCommand("cargo build")
##   vm.appendLine(plainBuildLine("Compiling foo"))
##   vm.setCode(0)
##   echo vm.output.val.len           # 1
##   echo vm.status.val               # bsSucceeded
##
## When the user clicks the Stop button, the view calls
## ``vm.cancelBuild()``.  The VM dispatches ``ct/build-cancel`` via the
## backend.  In production the legacy ``BuildComponent`` still listens
## on its IPC channel for actual cancellation; the VM exposing the same
## action keeps the signal flow self-contained for headless tests.

import std/json

import isonim/core/[signals, computation, owner]
import isonim/viewmodel

import ../backend/backend_service
import ../store/[replay_data_store, types]
import ./build_output_model

export build_output_model

type
  BuildVM* = ref object of ViewModel
    ## Reactive state for the Build panel.
    ##
    ## Mutable signals:
    ##   output           — stdout/stderr lines in arrival order.
    ##   errors           — structured build errors (path/line/message).
    ##   problems         — Problems-panel rows.
    ##   command          — the current build command string.
    ##   running          — true while the build is in progress.
    ##   code             — exit code of the last completed build (0
    ##                      when none).
    ##   autoScroll       — when true, the view scrolls the output
    ##                      container to the bottom after each append.
    ##   buildStartTime   — milliseconds-since-epoch timestamp; 0 when
    ##                      no build is running.
    ##
    ## Derived memos:
    ##   status           — coarse ``BuildStatus`` from the above flags.
    ##   isRunning        — convenience alias for ``status == bsRunning``.
    ##   hasOutput        — true when ``output`` is non-empty.
    store*: ReplayDataStore

    # -- Mutable state --
    output*: Signal[seq[BuildOutputLine]]
    errors*: Signal[seq[BuildErrorLine]]
    problems*: Signal[seq[BuildProblemLine]]
    command*: Signal[string]
    running*: Signal[bool]
    code*: Signal[int]
    autoScroll*: Signal[bool]
    buildStartTime*: Signal[float]
    # -- PLAT-56 (Build-Output-Pane.md §3.13) --
    cancelled*: Signal[bool]
      ## The current build was stopped by the user (`bsCancelled`).
    buildEndTime*: Signal[float]
      ## When the current build ended (ms since the epoch); 0 while running
      ## or before any build.
    clockMs*: Signal[float]
      ## The host's clock, ticked while a build runs (`tickClock`), which the
      ## elapsed time is measured against.
    number*: Signal[int]
      ## The current build's number in this window, from 1; 0 before any.
    noun*: Signal[string]
      ## What the current build is called in the words: "build", or "run"
      ## (the terminal's `:run`).
    history*: Signal[seq[BuildHistoryEntry]]
      ## The finished builds before the current one, NEWEST FIRST, at most
      ## `BuildHistoryMax` (§3.7).
    shownIndex*: Signal[int]
      ## Which build the pane shows: -1 the current one (the default, and
      ## what every new build returns to), else an index into `history`.
    reader*: BuildLineReader
      ## The current build's line reader (`build_output_model`).
    taskName*: Signal[string]
      ## The build task the current build runs (Build-Output-Pane.md §3.6),
      ## "" for a free command.
    diagnosticsOff*: bool
      ## The current build's task says `problemMatcher: none`: its lines are
      ## read and drawn, and none becomes a Problems row.
    folds*: Signal[seq[tuple[key: string; open: bool]]]
      ## D-71: the steps (and the warnings row) the user opened or folded by
      ## hand, by `stepKey`. A step nobody touched is open when
      ## `stepOpensByItself` says so.

    # -- Derived state --
    status*: Memo[BuildStatus]
    isRunning*: Memo[bool]
    hasOutput*: Memo[bool]

    # -- Callbacks wired by the host (ui_js.nim) after VM creation --
    onJumpToLine*: proc(path: string; line, col: int)
      ## Open a diagnostic row's file at its line.
      ##
      ## The pane's own header has documented `click→jumpToLocation` on these
      ## rows since the Karax→IsoNim migration, `lineClass` still puts
      ## `build-clickable` on every row with a parsed location, and
      ## `styles/components/status_bar.styl:106` still gives that class a
      ## `cursor: pointer` and a hover underline. The handler was dropped in
      ## commit 20e24939 and never replaced, so the rows have looked clickable
      ## and done nothing since — and `real-compiler-errors.spec.ts` asserts
      ## the CLASS, by name, which passes over exactly that.
      ##
      ## PLAT-56: with the column (`locationCol`, 0 when the compiler wrote
      ## none), as the PROBLEMS pane's rows navigate. The path is the
      ## compiler's, as written; resolving a relative one is the host's
      ## (`build_diagnostics.resolvedPath`).
    runBuild*: proc() ## Trigger a build-only (no re-record) action.
    pickTask*: proc()
      ## D-71: the verdict bar's task picker — open the host's list of build
      ## tasks (the desktop's `Ctrl+Shift+B` palette). Nil: no picker.
    cancelBuildProc*: proc()
      ## Stop the in-flight build, when the host has a way to.
      ##
      ## The pair of `runBuild`, and added for the same reason: the pane has
      ## one ■ and there is more than one thing that can be running behind it.
      ## `cancelBuild` below dispatches `ct/build-cancel` on the backend, which
      ## is the desktop `ct` process's channel — a browser tab has no such
      ## process, and its build is a wasm module in a Worker that stops by
      ## `worker.terminate()` and by nothing else.
      ##
      ## Nil on the desktop, where the backend dispatch is the right and only
      ## answer. A host that sets this is saying "I own the running thing",
      ## and the fallback below is skipped rather than also fired: sending
      ## `ct/build-cancel` into a browser's stub backend would resolve `{}` and
      ## make a Stop that did nothing look like one that worked.

# ---------------------------------------------------------------------------
# Actions
# ---------------------------------------------------------------------------

proc setCommand*(vm: BuildVM; command: string) =
  ## Set the active build command label.  Called by the legacy
  ## ``onBuildCommand`` handler.
  vm.command.val = command

proc setRunning*(vm: BuildVM; running: bool) =
  ## Toggle the running flag.  Used by the legacy onBuildCommand /
  ## onBuildCode handlers when the build starts and finishes.
  vm.running.val = running

proc setBuildStartTime*(vm: BuildVM; ms: float) =
  ## Set the build start timestamp.  ``0`` means no build is running.
  vm.buildStartTime.val = ms

proc setCode*(vm: BuildVM; code: int) =
  ## Record the exit code of the last completed build and flip the
  ## running flag to false.  Combines the two writes the legacy
  ## ``onBuildCode`` handler used to do separately so the derived
  ## ``status`` memo recomputes once instead of twice.
  vm.running.val = false
  vm.code.val = code

proc currentSnapshot*(vm: BuildVM): BuildSnapshot =
  ## The current build as a value (reactive: reads its signals).
  BuildSnapshot(number: vm.number.val, noun: vm.noun.val,
                command: vm.command.val, task: vm.taskName.val,
                output: vm.output.val, problems: vm.problems.val,
                status: vm.status.val, code: vm.code.val,
                startMs: vm.buildStartTime.val, endMs: vm.buildEndTime.val,
                latest: true)

proc shownSnapshot*(vm: BuildVM): BuildSnapshot =
  ## The build the pane shows: the current one, or the history entry the
  ## user picked.
  let i = vm.shownIndex.val
  let h = vm.history.val
  if i >= 0 and i < h.len: snapshotOf(h[i])
  else: vm.currentSnapshot()

proc showingLatest*(vm: BuildVM): bool =
  let i = vm.shownIndex.val
  i < 0 or i >= vm.history.val.len

proc showBuild*(vm: BuildVM; index: int) =
  ## Show history entry `index` (newest first), or the current build for -1
  ## or an index the history does not hold.
  vm.shownIndex.val = (if index >= 0 and index < vm.history.val.len: index
                       else: -1)

proc tickClock*(vm: BuildVM; nowMs: float) =
  ## The host's clock, for the elapsed time of a running build.
  vm.clockMs.val = nowMs

proc headerText*(vm: BuildVM): string = vm.shownSnapshot.headerText
proc durationText*(vm: BuildVM): string =
  vm.shownSnapshot.durationText(vm.clockMs.val)
proc statusText*(vm: BuildVM): string =
  ## The status bar's indicator — always the CURRENT build (§3.10).
  vm.currentSnapshot.statusText(vm.clockMs.val)
proc statusIcon*(vm: BuildVM): string = BuildStatusIcons[vm.status.val]

proc historyLabels*(vm: BuildVM): seq[string] =
  ## The picker's entries: the current build first, then the history, newest
  ## first.
  result.add BuildLatestLabel
  for e in vm.history.val:
    result.add historyLabel(e)

proc archiveCurrent(vm: BuildVM) =
  ## The current build, if one ran and ended, into the history (newest
  ## first, bounded).
  let cur = vm.currentSnapshot()
  if cur.status in {bsIdle, bsRunning} or cur.number <= 0:
    return
  var h = vm.history.val
  h.insert(entryOf(cur), 0)
  if h.len > BuildHistoryMax:
    h.setLen(BuildHistoryMax)
  vm.history.val = h

proc beginBuild*(vm: BuildVM; command: string; startMs: float;
                 noun = "build"; taskName = ""; problemMatcher = "") =
  ## A new build starts: the last one (if it ended) goes to the history, the
  ## output, the diagnostics and the reader start afresh, and the pane shows
  ## the new build (§3.7: "the most recent build is always shown by
  ## default").
  vm.archiveCurrent()
  vm.reader.reset()
  vm.output.val = @[]
  vm.errors.val = @[]
  vm.problems.val = @[]
  vm.cancelled.val = false
  vm.code.val = 0
  vm.command.val = command
  vm.noun.val = noun
  vm.taskName.val = taskName
  vm.diagnosticsOff = problemMatcher == "none"
  vm.buildStartTime.val = startMs
  vm.buildEndTime.val = 0.0
  vm.clockMs.val = startMs
  vm.number.val = vm.number.val + 1
  vm.shownIndex.val = -1
  vm.running.val = true

proc feedOutput*(vm: BuildVM; raw: string; isStdout: bool;
                 nowMs = 0.0): ReadBuildLine =
  ## One raw line of the current build's output (no newline): read by the
  ## build's reader, appended, and — when the shared rule makes it a
  ## diagnostic — appended to the build's problems too. The caller feeds the
  ## same row to the Problems pane's `ErrorsVM` (`result.fed`).
  ##
  ## `nowMs` is when it arrived (D-71: the steps' times); without one, the
  ## build's clock.
  result = vm.reader.read(raw, isStdout)
  result.line.atMs = (if nowMs > 0.0: nowMs else: vm.clockMs.val)
  if vm.diagnosticsOff:
    result.fed.problem = false
  var lines = vm.output.val
  lines.add result.line
  vm.output.val = lines
  if result.fed.problem:
    var rows = vm.problems.val
    rows.add result.fed.row
    vm.problems.val = rows
  if result.line.located:
    var entries = vm.errors.val
    entries.add BuildErrorLine(locationPath: result.line.locationPath,
                               locationLine: result.line.locationLine,
                               rawLocation: result.line.text,
                               other: result.fed.scanned.message)
    vm.errors.val = entries

proc feedChunk(vm: BuildVM; data: string; isStdout: bool): seq[ReadBuildLine] =
  ## A stream's write (`chunkLines`), line by line.
  for raw in chunkLines(data):
    result.add vm.feedOutput(raw, isStdout)

proc finishBuild*(vm: BuildVM; code: int; endMs: float; cancelled = false) =
  ## The current build ended: its exit code, when, and whether the user
  ## stopped it.
  vm.code.val = code
  vm.cancelled.val = cancelled
  vm.buildEndTime.val = endMs
  vm.clockMs.val = max(vm.clockMs.val, endMs)
  if vm.number.val <= 0:
    vm.number.val = 1
  vm.running.val = false

proc appendLine*(vm: BuildVM; line: BuildOutputLine) =
  ## Append a single rendered line to the output stream.
  ## Used by the legacy ``processBuildOutput`` after it has split the
  ## raw stdout/stderr chunk by newline and run ``parseBuildLocation``.
  var lines = vm.output.val
  lines.add(line)
  vm.output.val = lines

proc appendError*(vm: BuildVM; entry: BuildErrorLine) =
  ## Append a structured build error (used by the Errors panel).
  var entries = vm.errors.val
  entries.add(entry)
  vm.errors.val = entries

proc appendProblem*(vm: BuildVM; problem: BuildProblemLine) =
  ## Append a Problems-panel row.
  var entries = vm.problems.val
  entries.add(problem)
  vm.problems.val = entries

proc jumpToLine*(vm: BuildVM; line: BuildOutputLine) =
  ## Open the file a diagnostic row names, at the line it names.
  ##
  ## A no-op for a row with no parsed location — which is most of them, since
  ## every line of build output becomes a row and only the ones
  ## `parseBuildLocation` matched carry a path. The guard is here rather than
  ## in the view so that both renderer arms get it.
  if line.locationPath.len == 0 or line.locationLine <= 0:
    return
  if vm.onJumpToLine.isNil:
    return
  vm.onJumpToLine(line.locationPath, line.locationLine, line.locationCol)

proc clearOutput*(vm: BuildVM) =
  ## Clear all output / errors / problems and reset the exit code so
  ## the panel returns to ``bsIdle``.  Mirrors the legacy clear-button
  ## handler in ``buildHeaderControls``.
  vm.output.val = @[]
  vm.errors.val = @[]
  vm.problems.val = @[]
  vm.code.val = 0
  # PLAT-56: the current build is cleared as a whole — its verdict too
  # (`status` is idle with no command and no output); the history is kept.
  if not vm.running.val:
    vm.command.val = ""
    vm.cancelled.val = false
    vm.buildStartTime.val = 0.0
    vm.buildEndTime.val = 0.0
  vm.shownIndex.val = -1

proc setAutoScroll*(vm: BuildVM; on: bool) =
  ## Set the auto-scroll preference.  The view re-scrolls to the
  ## bottom inside an effect that watches both ``output`` and
  ## ``autoScroll``.
  vm.autoScroll.val = on

proc toggleAutoScroll*(vm: BuildVM) =
  ## Flip the auto-scroll preference.
  vm.autoScroll.val = not vm.autoScroll.val

proc cancelBuild*(vm: BuildVM) =
  ## Ask the host that owns the running build to stop it.
  ##
  ## This used to fall back to ``vm.store.backend.send("ct/build-cancel")``
  ## when no host was installed, described in the comment above it as the
  ## "legacy IPC channel" that "production code also calls directly from the
  ## view". Both halves of that were wrong:
  ##
  ##   * ``ct/build-cancel`` is not an IPC channel. It went to the DAP
  ##     backend, and `backend/dap_dialect.md` §7 records it as one of nine
  ##     commands with no engine implementation — no arm in either dispatch
  ##     table in ``dap_server.rs``.
  ##   * No view calls any build-cancel channel directly. Searching the
  ##     renderer for one turns up ``cancelBuildAutoDismiss`` (which dismisses
  ##     a notification) and nothing else.
  ##
  ## So the fallback stopped nothing, and the view test asserting the dispatch
  ## passed over it.
  ##
  ## **Known product defect:** the only host that installs ``cancelBuildProc``
  ## is the web/Noir pane (``ui/web_noir_build.nim``, which terminates the
  ## Worker). On the desktop the field is nil, so ■ Stop currently does not
  ## stop a desktop build. Removing the dead dispatch does not cause that — it
  ## stops the code from claiming otherwise. Fixing it needs a real desktop
  ## cancellation path, which is a product decision and not a rename.
  if vm.cancelBuildProc.isNil:
    return
  vm.cancelBuildProc()

# ---------------------------------------------------------------------------
# D-71: folding steps, the first error
# ---------------------------------------------------------------------------

const BuildWarningsRowKey* = "warnings"

proc stepKey*(s: BuildSnapshot; index: int): string =
  ## A step's key in `folds`: the build's number and the step's place.
  $s.number & ":" & $index

proc warningsKey*(s: BuildSnapshot): string =
  $s.number & ":" & BuildWarningsRowKey

proc isOpen*(vm: BuildVM; key: string; byItself: bool): bool =
  ## Whether the row `key` is open: as the user left it, else `byItself`.
  for f in vm.folds.val:
    if f.key == key:
      return f.open
  byItself

proc toggleFold*(vm: BuildVM; key: string; byItself: bool) =
  ## Open a folded row, fold an open one.
  let now = not vm.isOpen(key, byItself)
  var f = vm.folds.val
  var found = false
  for x in f.mitems:
    if x.key == key:
      x.open = now
      found = true
  if not found:
    f.add((key: key, open: now))
  vm.folds.val = f

proc jumpToFirstError*(vm: BuildVM) =
  ## The verdict bar's main action: open the first error the shown build
  ## names, in the editor.
  let s = vm.shownSnapshot()
  let i = s.firstErrorLine
  if i >= 0:
    vm.jumpToLine(s.output[i])

# ---------------------------------------------------------------------------
# Factory
# ---------------------------------------------------------------------------

proc createBuildVM*(store: ReplayDataStore): BuildVM =
  ## Create a BuildVM inside a reactive root owned by ``withViewModel``.
  ## The reactive root is disposed via ``vm.dispose()``.
  ##
  ## Sets up:
  ## 1. Mutable signals with sensible defaults (no output, not running,
  ##    auto-scroll enabled to match the legacy default).
  ## 2. Derived memos for ``status``, ``isRunning``, and ``hasOutput``.
  withViewModel proc(dispose: proc()): BuildVM =
    let output = createSignal(newSeq[BuildOutputLine]())
    let errors = createSignal(newSeq[BuildErrorLine]())
    let problems = createSignal(newSeq[BuildProblemLine]())
    let command = createSignal("")
    let running = createSignal(false)
    let code = createSignal(0)
    let autoScroll = createSignal(true)
    let buildStartTime = createSignal(0.0)
    let cancelled = createSignal(false)
    let buildEndTime = createSignal(0.0)
    let clockMs = createSignal(0.0)
    let number = createSignal(0)
    let noun = createSignal("build")
    let history = createSignal(newSeq[BuildHistoryEntry]())
    let shownIndex = createSignal(-1)
    let taskName = createSignal("")
    let folds = createSignal(newSeq[tuple[key: string; open: bool]]())

    # Derived: coarse status, recomputed from running/code/output.
    # PLAT-56: idle means NO BUILD — no command and no output — rather than
    # "no output": a build that failed without a word is a failed build, and
    # one that was stopped is a cancelled one.
    let status = createMemo[BuildStatus] proc(): BuildStatus =
      if running.val:
        bsRunning
      elif output.val.len == 0 and command.val.len == 0:
        bsIdle
      elif cancelled.val:
        bsCancelled
      elif code.val != 0:
        bsFailed
      else:
        bsSucceeded

    let isRunning = createMemo[bool] proc(): bool =
      status.val == bsRunning

    let hasOutput = createMemo[bool] proc(): bool =
      output.val.len > 0

    BuildVM(
      store: store,
      output: output,
      errors: errors,
      problems: problems,
      command: command,
      running: running,
      code: code,
      autoScroll: autoScroll,
      buildStartTime: buildStartTime,
      cancelled: cancelled,
      buildEndTime: buildEndTime,
      clockMs: clockMs,
      number: number,
      noun: noun,
      history: history,
      shownIndex: shownIndex,
      taskName: taskName,
      folds: folds,
      status: status,
      isRunning: isRunning,
      hasOutput: hasOutput,
      disposeProc: dispose,
    )
