## LAYER RULE — `src/frontend/host/` is the NATIVE HOST layer both native
## front-ends share (the terminal and the GPUI window), and with
## `src/frontend/tui/host/` it is outside the Embed SDK facade.
##
## A module here may import everything `src/frontend/tui/app/` may, and
## additionally `backend/stdio_backend`, `viewmodel/headless_session`,
## `std/osproc`, `std/posix` and `nim_pty`. That is not a relaxation of the
## boundary; it is where the boundary is drawn.
##
## The reason is in CodeTracer-Embed-SDK.md §3.2 and is worth restating,
## because it is the argument that put the TUI in this repository at all:
## `codetracer_embed` deliberately withholds `backend/stdio_backend` and
## `viewmodel/headless_session` — the only modules that spawn a local
## `replay-server` for a `.ct` folder on disk. A front-end that lived outside
## this repo could therefore not open a local trace through the sanctioned
## surface at all. So the capability is not smuggled in; it is isolated in one
## named directory, on the other side of a line that
## `ci/test/sdk-facade-boundary.sh` records as an explicit exemption and
## `src/frontend/tui/tests/test_tui_facade_boundary.nim` enforces from the
## `app/` side.
##
## This directory carries NO `.sdk-consumer` marker, and that absence is
## load-bearing: adding one would make every module here a declared consumer
## and the facade guard would immediately, correctly, fail.
##
## host/native_host.nim — the process-owning side of the terminal front-end.
##
## ## What this is
##
## The counterpart of `viewmodel/headless_session.nim` for a terminal rather
## than for a test suite: it resolves a trace folder against the real
## filesystem, finds `replay-server` the way every other suite in this repo
## finds it, spawns it, and hands the resulting `BackendService` to
## `app/tui_app.nim`, which cannot build one.
##
## ## What it is not
##
## It is not the application. It holds no views, no layout and no ViewModel
## state, and nothing here is reactive. `TuiApp` is handed a backend and is
## otherwise unaware that a process exists — which is what lets the whole
## `app/` layer be exercised at Tier 1 with no child process at all.

when defined(js):
  {.error: "src/frontend/tui/host is native-only: it spawns replay-server.".}

import ../../common/tool_lookup
import std/[algorithm, json, monotimes, os, osproc, posix, sets, streams,
            strutils, times]

import isonim/core/signals   # `Signal.val`, for `PaneLoad`'s reads of the store
import isonim/core/async_compat   # `drainPlatformCallbacks`: applies the answers

import headless_session
import sdk/stop_loader   # the SDK's per-stop loads, which `loadStopPanes` runs
import store/types as store_types   # `FilesystemEntryNode`
from store/replay_data_store import applySymbolsResponse   # the omnibar's symbols
import viewmodels/filesystem_vm   # the replay file tree's `setRoot`
from viewmodels/calltrace_vm import selectEntry, currentCallInSectionOf   # PLAT-49 part B
from viewmodels/debug_controls_vm import invokeToolbarAction   # M76: the native Stop
from viewmodels/omnibar_vm import OmnibarEntry, OmnibarMode   # `recordingsBeside`
import ../../common/trace_source_paths   # the shared source-folder rule
import ../recording_runs   # what may be run from the loaded recording
import ./project_listing   # #892: the live-disk walk, Edit mode's own
from ../../ct/trace/trace_folder_meta import CtfsMetaDat, readTraceFolderMeta  # #892
import ../../common/replay_server_path   # the one replay-server search order
import ../viewmodel/host/find_in_files   # PLAT-57: the one search runner
from ../viewmodel/host/native_visual_replay_host import recordingHasGraphics
from viewmodels/search_results_vm import SearchResultsVM, acceptBatch
import ../../ct/trace/trace_kind   # the shared test-oracle refusal
import ../../ct/trace/recorder_output   # `ct record-test`'s recording id
export headless_session

type
  TuiHostError* = object of CatchableError
    ## A host-side failure a user can act on: no such trace folder, no
    ## `replay-server`. Every message names what to do about it, because the
    ## alternative — a stack trace out of the DAP handshake — diagnoses the
    ## symptom rather than the cause.

proc raiseHost(msg: string) {.noreturn.} =
  raise newException(TuiHostError, msg)

proc repoRoot(): string =
  ## The checkout this binary was built from, found by walking up from this
  ## source file until a marker appears.
  ##
  ## `currentSourcePath` rather than `getAppDir`: the test lane's binaries live
  ## in a nimcache directory that is nowhere near the checkout, and resolving
  ## `replay-server` relative to the executable would find nothing there. The
  ## markers are the same pair the ViewModel suites walk for.
  var dir = currentSourcePath().parentDir
  while true:
    if dirExists(dir / "src" / "db-backend") and fileExists(dir / "justfile"):
      return dir
    let parent = dir.parentDir
    if parent == dir:
      break
    dir = parent
  raiseHost("could not locate the codetracer checkout from " &
            currentSourcePath())

proc findReplayServer*(): string =
  ## Where `replay-server` is, or "" when it has not been built.
  ##
  ## The search order is `src/common/replay_server_path`'s, and deliberately
  ## not a list of this module's own: `REPLAY_SERVER_BIN`, the output root the
  ## build published (`CT_BUILD_OUT_ROOT`, `CODETRACER_BUILD_DIR`), the Repro
  ## and tup trees, and cargo's own directories last. Every headless suite
  ## resolves through the same module, because a front-end that looked
  ## somewhere else would find a different binary than the tests do — and
  ## that is exactly what happened while this list was private: it did not
  ## know the Repro output root, so a `repro`-built checkout ran a stale cargo
  ## engine and the window hung on a DAP read with no output at all
  ## (codetracer-pm
  ## `issues/2026-09-29-replay-server-discovery-misses-the-repro-build-output-root.md`).
  ##
  ## Returns "" rather than raising: a caller that only wants `--version` must
  ## not need a backend, and CTUI-1's fixture provider needs to be able to
  ## report the absence as a named, counted prerequisite rather than catch an
  ## exception.
  locateReplayServer()

proc traceFolderProblem*(path: string): string
  ## Forward-declared; defined below.

proc findCtBinary*(): string =
  ## PLAT-51: where `ct` is, for a welcome tab's "Record new trace" — `CT_BIN`,
  ## then beside `replay-server` (an installed suite ships them together), then
  ## this checkout's debug build, then `PATH`. "" when there is none.
  let envBin = getEnv("CT_BIN", "")
  if envBin.len > 0:
    let named = configuredTool("CT_BIN", envBin)
    if named.len > 0 or not envBin.isBareName:
      return named
  let rs = findReplayServer()
  if rs.len > 0 and fileExists(rs.parentDir / "ct"):
    return rs.parentDir / "ct"
  let candidate = repoRoot() / "src" / "build-debug-repro" / "bin" / "ct"
  if fileExists(candidate):
    return candidate
  findTool("ct")

proc nativeCtBinary*(): string =
  ## `findCtBinary` under a name of its own: this module re-exports
  ## `headless_session`, whose narrower `findCtBinary` (no `PATH`, raises) a
  ## caller importing both would otherwise be ambiguous with. PLAT-53's Test
  ## Results host (`test_results_source`) runs `ct test run` with it.
  findCtBinary()

type
  NativeRecordJob* = ref object
    ## PLAT-51 deliverable 8: a welcome tab's `ct record`, running. The host
    ## polls it (`pollRecordJob`) from the loop that reads its input, so the
    ## screen keeps answering while the program is recorded.
    process*: Process
    outputFolder*: string
    logPath*: string
    program*: string
    done*: bool
    ok*: bool
    message*: string
    testRun*: bool
      ## A `ct record-test` (`startRecordTestJob`): it records into the
      ## trace store, and says where by the recording id it prints.
    recordingId*: string
      ## That id, once the run finished.

proc startRecordJob*(program: string; args: seq[string];
                     outputFolder: string): NativeRecordJob =
  ## `ct record -o <outputFolder> <program> -- <args>`, in the background,
  ## its output to a log beside the recording. Refused (done, not ok, with
  ## why) when there is no `ct` or the program is not there.
  result = NativeRecordJob(outputFolder: outputFolder, program: program)
  let ct = findCtBinary()
  if ct.len == 0:
    result.done = true
    result.message = "no ct found to record with; set CT_BIN"
    return
  let target = absolutePath(program.expandTilde())
  if not fileExists(target) and not dirExists(target):
    result.done = true
    result.message = "no such program: " & target
    return
  try:
    createDir(outputFolder.parentDir)
  except CatchableError:
    discard
  result.logPath = outputFolder & ".log"
  var argv = @["record", "-o", outputFolder, target]
  if args.len > 0:
    argv.add "--"
    argv.add args
  try:
    result.process = startProcess(ct, workingDir = target.parentDir,
                                  args = argv,
                                  options = {poStdErrToStdOut})
  except CatchableError as e:
    result.done = true
    result.message = "could not start ct record: " & e.msg
    result.process = nil

proc ownRecordingAt*(traceFolder: string): bool =
  ## Whether the trace store holds the recording in `traceFolder` as one the
  ## record command made on this machine (`ct trace-metadata --path`, its
  ## `ownRecording`). False when there is no ct, no such recording or no
  ## answer that says so.
  let ct = findCtBinary()
  if ct.len == 0 or traceFolder.len == 0:
    return false
  try:
    let p = startProcess(ct, args = ["trace-metadata", "--path=" & traceFolder],
                         options = {poStdErrToStdOut})
    defer: p.close()
    let output = p.outputStream.readAll()
    if p.waitForExit() != 0:
      return false
    # The row is the answer's JSON object that carries the mark ("null" when
    # the store has no recording there); another JSON line, such as a log
    # line, is passed over.
    for line in output.splitLines:
      if line.startsWith('{'):
        let row =
          try: parseJson(line)
          except CatchableError: nil
        if not row.isNil and row.kind == JObject and row.hasKey("ownRecording"):
          return row["ownRecording"].getBool(false)
  except CatchableError:
    result = false

proc startRecordTestJob*(path, traceFolder: string): NativeRecordJob =
  ## THE DESKTOP'S RUN-TESTS (`ui/debug.nim`'s `run-tests` action, answered
  ## by `index/traces.onRunTest`): `ct record-test "" <path> 0 0
  ## --with-diff=HEAD --store-trace-folder-for-pid=<pid>` in the background —
  ## the tests of the file the debugger is in, recorded. Its log is a
  ## temporary file; `recordingId` names the recording when it finishes.
  ## `path` is a location the recording in `traceFolder` names, so the run
  ## is refused (done, not ok, with why) unless that recording is one the
  ## record command made on this machine (`recording_runs.runTestRefusal`).
  result = NativeRecordJob(program: path, testRun: true)
  let ct = findCtBinary()
  if ct.len == 0:
    result.done = true
    result.message = "no ct found to run the tests with; set CT_BIN"
    return
  let refusal = runTestRefusal(recordingLoaded = true,
                               ownRecording = ownRecordingAt(traceFolder))
  if refusal.len > 0:
    result.done = true
    result.message = refusal
    return
  result.logPath = getTempDir() / ("codetracer-record-test-" &
                                   $getCurrentProcessId() & ".log")
  try:
    writeFile(result.logPath, "")
    result.process = startProcess(ct, workingDir = path.parentDir,
      args = @["record-test", "", path, "0", "0", "--with-diff=HEAD",
               "--store-trace-folder-for-pid=" & $getCurrentProcessId()],
      options = {poStdErrToStdOut})
  except CatchableError as e:
    result.done = true
    result.message = "could not start ct record-test: " & e.msg
    result.process = nil

proc recordingFolderOf*(recordingId: string): string =
  ## Where the trace store keeps a recording (`ct trace-metadata --id`, as
  ## the desktop's `findTraceWithCodetracer` asks), or "".
  let ct = findCtBinary()
  if ct.len == 0 or recordingId.len == 0:
    return ""
  try:
    let (output, code) = execCmdEx(quoteShellCommand(
      [ct, "trace-metadata", "--id=" & recordingId]))
    if code != 0:
      return ""
    let start = output.find('{')
    if start < 0:
      return ""
    result = parseJson(output[start .. ^1]){"outputFolder"}.getStr("")
  except CatchableError:
    result = ""

proc readableNow(fd: FileHandle): bool =
  ## Whether `fd` has bytes (or its end) to read NOW. Not `osproc.hasData`:
  ## on POSIX that is a `select` with no timeout, which BLOCKS until the
  ## child writes, so a poll of a quiet `ct record` froze the window for as
  ## long as the recorded program said nothing.
  var p = TPollfd(fd: cint(fd), events: POLLIN)
  posix.poll(addr p, 1, 0) == 1 and (p.revents and (POLLIN or POLLHUP)) != 0

proc drainRecordOutput(job: NativeRecordJob): string =
  ## What the child has written so far, WITHOUT BLOCKING: the fd is asked with
  ## a zero timeout and read as raw bytes, because a `readLine` would wait for
  ## the end of a line the child may not finish for a while.
  var buf: array[4096, char]
  let fd = job.process.outputHandle
  while readableNow(fd):
    let n = posix.read(fd, addr buf[0], buf.len)
    if n <= 0:
      break
    for i in 0 ..< n:
      result.add buf[i]

proc pollRecordJob*(job: NativeRecordJob): bool =
  ## Whether the job FINISHED on this poll (once): `ok` and `message` say
  ## how. It returns at once, quiet child or not. The recorder's output is
  ## drained so a chatty program cannot fill the pipe and stall it.
  if job.isNil or job.done:
    return false
  if job.process.isNil:
    job.done = true
    return true
  var chunk = job.drainRecordOutput()
  let code = job.process.peekExitCode()
  if code != -1:
    # The child is gone, so all it ever wrote is in the pipe; the log must
    # hold the tail (`record-test`'s recording id is read from it).
    chunk.add job.drainRecordOutput()
  if chunk.len > 0:
    try:
      let f = open(job.logPath, fmAppend)
      f.write(chunk)
      f.close()
    except CatchableError:
      discard
  if code == -1:
    return false
  job.done = true
  if job.testRun:
    var log = ""
    try: log = readFile(job.logPath)
    except CatchableError: discard
    job.recordingId = recordingIdFromOutput(log)
    job.ok = code == 0 and job.recordingId.len > 0
    if code == 0 and job.recordingId.len == 0:
      job.message = "ct record-test finished without reporting a " &
                    "recording id, so there is nothing to replay"
  else:
    # `ct record` exits with the recorded program's code, so a failed program
    # still has a recording: the `recordingId:` line says so.
    var log = ""
    try: log = readFile(job.logPath)
    except CatchableError: discard
    job.ok = (code == 0 or recordingIdFromOutput(log).len > 0) and
             traceFolderProblem(job.outputFolder).len == 0
  job.process.close()
  if not job.ok and job.message.len == 0:
    var last = ""
    try:
      for l in readFile(job.logPath).splitLines():
        if l.strip.len > 0:
          last = l.strip
    except CatchableError:
      discard
    job.message = (if job.testRun: "running the tests of " else: "recording ") &
                  job.program & " failed (exit " & $code &
                  ")" & (if last.len > 0: ": " & last else: "")
  true

proc replayServerRemedy*(): string =
  ## What to tell a user whose `replay-server` is missing. One string, so the
  ## host and every future caller name the same command.
  "no replay-server found; set REPLAY_SERVER_BIN, or build one with " &
  "`cd src/db-backend && cargo build`"

proc resolveTraceFolder*(path: string): string =
  ## Turn a command-line trace path into an absolute directory, or fail saying
  ## why.
  ##
  ## `app/cli.nim` returns the path exactly as it was typed and does no
  ## filesystem I/O — resolving it against the process's working directory is
  ## this side of the line, and so is deciding that it does not exist.
  if path.len == 0:
    raiseHost("no trace folder given")
  let absolute = absolutePath(path.expandTilde())
  if not dirExists(absolute):
    if fileExists(absolute):
      raiseHost("'" & path & "' is a file; a CodeTracer trace is a folder")
    raiseHost("no such trace folder: " & absolute)
  absolute

proc traceFolderProblem*(path: string): string =
  ## "" when `path` holds something `replay-server` can open, and what is wrong
  ## with it otherwise.
  ##
  ## ## Why this exists, measured rather than supposed
  ##
  ## CTUI-11 pointed the shipped binary at a directory that is not a recording
  ## (the checkout root) and it HUNG: the driver had already claimed the
  ## terminal and painted "opening …", `replay-server` refused the folder and
  ## exited 2 without writing one byte of DAP, and the handshake's blocking read
  ## never returned. The user was left with a claimed alternate screen, no
  ## input loop yet running, and no key that could end it — the worst shape a
  ## failure can take in a full-screen application.
  ##
  ## So the shape is checked BEFORE anything is spawned and before the terminal
  ## is claimed. It is a cheap `stat`, and it turns the overwhelmingly common
  ## mistake — a mistyped or wrong path — into a named refusal on the ordinary
  ## screen.
  ##
  ## ## What it does NOT claim
  ##
  ## That the recording is INTACT. A folder with a truncated `trace.bin` passes
  ## here and fails in the engine.
  ##
  ## CTUI-11 recorded that as an OPEN WEDGE — such a folder hung the handshake
  ## behind a claimed alternate screen — and CTUI-14 closed it, in
  ## `backend/stdio_backend.DapReadBound` rather than here. The division is the
  ## point and is worth stating: THIS function refuses a folder that is not a
  ## recording, cheaply and before anything is spawned; the BOUND survives a
  ## folder that is a recording's shape and is not a recording, which no `stat`
  ## can tell apart from one that is. `openLocalTrace` below installs it.
  ##
  ## ## The three shapes
  ##
  ## The same three `src/frontend/tui/tests/fixtures/fixture_provider.
  ## isUsableTraceDir` recognises, which are in turn the ones
  ## `src/tests/gui/tests/noir-space-ship/noir_space_ship_test.nim` has always
  ## recognised. Spelled again here rather than shared, because that one is a
  ## TEST helper and a shipped binary must not depend on the test tree; the two
  ## are cross-referenced so a fourth shape is added to both.
  if not dirExists(path):
    return "no such folder"
  if fileExists(path / "trace.bin"):
    return ""
  if dirExists(path / "rr"):
    return ""
  for kind, entry in walkDir(path):
    if kind == pcFile and entry.endsWith(".ct"):
      return ""
  # A `trace.json` event stream is test-oracle output, not a recording; say
  # so in the words every other CodeTracer entry point uses.
  if fileExists(path / TestOracleTraceFileName):
    return testOracleRefusal(path / TestOracleTraceFileName)
  "it holds no `trace.bin`, no `rr/` and no `.ct` container, so it is not a " &
  "CodeTracer recording"

const
  DefaultHandshakeMs* = 30_000
    ## How long the TUI waits for ONE message from `replay-server` before it
    ## gives the terminal back and says so.
    ##
    ## THIRTY SECONDS IS DELIBERATELY GENEROUS, and it can be because it is not
    ## the only way out: the same bound watches the keyboard, so an attended
    ## session never waits this out — `Ctrl+c` ends it at once. What the clock
    ## is for is the UNATTENDED session, where there is nobody to press
    ## anything: a `ct tui` in a pane nobody is watching, or a CI job. A budget
    ## tight enough to be felt would instead have to be defended against every
    ## slow recording on every loaded machine, and losing that argument means
    ## refusing to open a trace that was merely slow.
    ##
    ## PER MESSAGE, not per session. See `DapReadBound.timeoutMs`.
    ##
    ## The GPUI window uses the same default while it opens a recording
    ## (`gpui_host.openGpuiTrace`): it has no window to take a keystroke yet,
    ## so for it the clock is the ONLY way out, and the argument above for a
    ## generous budget applies with more force, not less.
  DefaultOpenProgressCapMs* = 600_000
    ## The most an open may take while the engine keeps logging its
    ## progress (`DapReadBound.progressCapMs`): ten minutes. The handshake
    ## budget above then measures SILENCE, stdout and stderr together, and
    ## this caps a replay that logs for ever without answering.
  HandshakeEnvVar* = "CODETRACER_TUI_HANDSHAKE_MS"
    ## Overrides `DefaultHandshakeMs`, in milliseconds.
    ##
    ## NOT A COMMAND-LINE FLAG. §6.2 is a published surface and this is a knob
    ## for a test that needs the clock to fire in seconds rather than in
    ## half a minute — `tests/real_terminal/test_real_pty_lifecycle.nim` is the
    ## reason it exists. `app/cli.parseTuiCommand` therefore never sees it and
    ## `TuiHelpText` never mentions it.

proc handshakeBudgetMs*(envVar = HandshakeEnvVar): int =
  ## The per-message budget this process will use, from the environment
  ## variable `envVar` or from `DefaultHandshakeMs`.
  ##
  ## A value that does not parse, or that is not positive, falls back to the
  ## default rather than disabling the bound: "the clock is off" is exactly the
  ## state this milestone exists to remove, and it must not be reachable by
  ## mistyping an environment variable.
  ##
  ## `envVar` is a parameter because each native front-end has its own knob —
  ## the terminal reads `HandshakeEnvVar`, the GPUI window
  ## `gpui_host.GpuiHandshakeEnvVar` — and both must parse it by THIS rule: a
  ## second copy of the fallback is a second place where a typo could switch
  ## the clock off.
  let raw = getEnv(envVar, "")
  if raw.len == 0:
    return DefaultHandshakeMs
  try:
    let parsed = parseInt(raw.strip())
    if parsed > 0: parsed else: DefaultHandshakeMs
  except ValueError:
    DefaultHandshakeMs

# §8b's stall after the open, raised by `newHeadlessDebugSession` and by
# `tui_session`; re-exported for the terminal's call sites that report it.
export headless_session.EngineStalledAfterOpenError

const StalledAfterOpenPhrase* =
  "the replay engine stopped answering after the recording opened"
  ## §8b's wording for `EngineStalledAfterOpenError`, shared by every
  ## terminal call site that reports one.

proc stalledAfterOpenReport*(program, folder, detail: string;
                             envVar = HandshakeEnvVar): seq[string] =
  ## The two stderr lines a run that ends on `EngineStalledAfterOpenError`
  ## prints: what happened, naming the folder and the budget (`detail` is the
  ## stall's own message), then a remedy that does NOT suggest re-recording.
  @[program & ": " & folder & ": " & StalledAfterOpenPhrase & " (" & detail &
      ")",
    "  the engine read the recording and then went quiet on a request; run" &
      " again, or raise " & envVar & " if the host is slow, and report it" &
      " with the engine's log if it recurs."]

const
  MaxListedRecordings* = 64
    ## How many recordings `recordingsBeside` lists: a folder of thousands
    ## must not stall the omnibar's opening.

proc recordingsBeside*(traceFolder: string): seq[OmnibarEntry] =
  ## PLAT-49 part B: THE RECORDINGS A NEW SESSION TAB CAN OPEN without the
  ## user typing a path — every folder beside `traceFolder` (its own
  ## included) that `traceFolderProblem` accepts, as `omRecording` omnibar
  ## entries (its name, its parent, its absolute path), in name order. The
  ## native front-ends' answer to the desktop's welcome screen, which lists
  ## the recordings its index knows; a typed path is accepted too
  ## (`omnibar_vm.rankOmnibar`).
  if traceFolder.len == 0:
    return
  let parent = parentDir(absolutePath(traceFolder.expandTilde()))
  if not dirExists(parent):
    return
  var found: seq[string] = @[]
  for kind, path in walkDir(parent):
    if kind notin {pcDir, pcLinkToDir}:
      continue
    if traceFolderProblem(path).len == 0:
      found.add path
    if found.len >= MaxListedRecordings:
      break
  found.sort()
  for path in found:
    result.add OmnibarEntry(kind: OmnibarMode.omRecording,
                            label: extractFilename(path),
                            detail: parent, target: path)

# ---------------------------------------------------------------------------
# M76 (codetracer#843): THE NATIVE STOP
# ---------------------------------------------------------------------------
#
# Debugger-Controls.md § "Ending a session from inside it", requirement 2:
# "The replay backend for that session is terminated." `DebugControlsVM`'s
# `invokeToolbarAction` is "the one route a button, a key chord and a menu
# item take, on every front-end", and its `stop` entry is a host's to supply
# (`defaultDebugCommands` cannot end a process). Until M76 no native host
# supplied it, so `invokeToolbarAction("stop")` was a silent no-op on the
# terminal and GPUI. `openLocalTrace` — the one function both native front
# ends open a recording with — now installs it, so no native session has a
# nil Stop, and both front ends' Stop (button, menu, chord) goes through it
# (`stopThroughControls`).

type
  NativeStopOutcome* = object
    ## What the native Stop did to the session's replay — a VALUE, so a test
    ## and a host read the same fact.
    ended*: bool
      ## The replay was running and has been ended by this call.
    pid*: int
      ## The `replay-server` that was ended (or that had already gone), -1
      ## when the session had none.
    message*: string

proc endDebugSession*(s: HeadlessDebugSession): NativeStopOutcome =
  ## End the session's replay: the SDK session disposed and the
  ## `replay-server` child terminated, its handles released
  ## (`HeadlessDebugSession.close`). Idempotent: a session already ended
  ## answers `ended = false` and says so. The workspace's return to Edit mode
  ## and the tab that survives as an edit tab (requirements 1 and 3) are the
  ## front end's.
  result.pid = s.replayPid()
  if not s.replayRunning():
    result.message = "the debugging session had already ended"
    s.close()
    return
  s.close()
  result.ended = true
  result.message = "stopped the debugging session"

proc installNativeStop*(s: HeadlessDebugSession;
                        afterStop: proc() {.closure.} = nil) =
  ## Give the session's `DebugControlsVM` its host Stop: `commands.stop` ends
  ## this session's replay (`endDebugSession`), then runs `afterStop` — the
  ## front end's own half (its mode, its tab, forgetting the session), so a
  ## caller that reaches the ViewModel's Stop from anywhere leaves the front
  ## end consistent, not holding a dead engine. Installed again by a front end
  ## that has its half to add (`tui_session.header`).
  let vm = s.session.debugControlsVM
  if vm.isNil:
    return
  let sess = s
  vm.commands.stop = proc() =
    discard sess.endDebugSession()
    if not afterStop.isNil:
      afterStop()

proc stopThroughControls*(s: HeadlessDebugSession): NativeStopOutcome =
  ## A native front end's Stop, through THE route: the session's
  ## `DebugControlsVM.invokeToolbarAction("stop")`, which runs the host Stop
  ## `installNativeStop` gave it. Answers what happened to the replay.
  result.pid = s.replayPid()
  let wasRunning = s.replayRunning()
  let vm = s.session.debugControlsVM
  if vm.isNil or vm.commands.stop.isNil:
    # A session built without `openLocalTrace` (a test harness): end it the
    # same way, directly, rather than leaving its engine running.
    result = s.endDebugSession()
    return
  if not wasRunning:
    result.message = "the debugging session had already ended"
    return
  vm.invokeToolbarAction("stop")
  result.ended = wasRunning and not s.replayRunning()
  result.message =
    if result.ended: "stopped the debugging session"
    else: "the replay did not end"

proc openLocalTrace*(traceFolder: string;
                     bound: DapReadBound = DapReadBound(interruptFd: -1)
                    ): HeadlessDebugSession =
  ## Spawn `replay-server` on `traceFolder` and complete the DAP handshake.
  ##
  ## The one operation in the whole TUI that the Embed SDK facade cannot
  ## express, and therefore the one that decided this directory exists.
  ##
  ## `bound` is CTUI-14's clock and escape hatch. It defaults to the zero value
  ## so a caller that has no terminal to lose — a fixture builder, a probe —
  ## keeps the reads it always had; `main.nim` builds a real one.
  let resolved = resolveTraceFolder(traceFolder)
  let problem = traceFolderProblem(resolved)
  if problem.len > 0:
    raiseHost(resolved & ": " & problem)
  let bin = findReplayServer()
  if bin.len == 0:
    raiseHost(replayServerRemedy())
  try:
    # An own recording reads a source it carries no copy of where it names
    # it; any other recording reads only its own copies.
    result = newHeadlessDebugSession(resolved, bin, handshake = bound,
                                     hostSourceReads = ownRecordingAt(resolved))
  except DapLaunchRefusedError as e:
    # A RECORDING THAT CARRIES GRAPHICS STILL OPENS. The graphics do not need
    # this engine, and the desktop shows the Visual Replay panes of a recording
    # whose debugging session is refused (a Linux `--attach=premain` recording:
    # the debug server has no stage0 boundary to replay from, and it is the only
    # attach that captures GL). Without graphics there is nothing to show and
    # the refusal stays what ends the open.
    if not recordingHasGraphics(resolved):
      raise
    result = newRefusedDebugSession(resolved, bin, e.msg)
  result.installNativeStop()

type
  OpeningLocalTrace* = ref object
    ## `openLocalTrace`, driven from a host's own loop
    ## (`headless_session.OpeningDebugSession`): the terminal keeps
    ## answering while the engine reads the recording.
    opening*: OpeningDebugSession
    resolved*: string
    bin: string

proc beginOpenLocalTrace*(traceFolder: string;
                          bound: DapReadBound = DapReadBound(interruptFd: -1)
                         ): OpeningLocalTrace =
  ## `openLocalTrace`'s checks, then the handshake's first request.
  let resolved = resolveTraceFolder(traceFolder)
  let problem = traceFolderProblem(resolved)
  if problem.len > 0:
    raiseHost(resolved & ": " & problem)
  let bin = findReplayServer()
  if bin.len == 0:
    raiseHost(replayServerRemedy())
  OpeningLocalTrace(opening: beginOpening(resolved, bin, bound,
                                          hostSourceReads = ownRecordingAt(resolved)),
                    resolved: resolved, bin: bin)

proc advanceOpenLocalTrace*(o: OpeningLocalTrace): bool =
  ## `advanceOpening`; true once the session can be built.
  o.opening.advanceOpening()

proc finishOpenLocalTrace*(o: OpeningLocalTrace): HeadlessDebugSession =
  ## The session `openLocalTrace` returns.
  result = o.opening.finishOpening()
  result.installNativeStop()

proc refusedLocalTrace*(o: OpeningLocalTrace;
                        refusal: string): HeadlessDebugSession =
  ## `openLocalTrace`'s answer to a refused recording that carries graphics
  ## (the session opens for them); nil when it carries none, so the refusal
  ## ends the open.
  if not recordingHasGraphics(o.resolved):
    return nil
  result = newRefusedDebugSession(o.resolved, o.bin, refusal)
  result.installNativeStop()

# ---------------------------------------------------------------------------
# The panes' producers — ONE set, called by both native front-ends
# ---------------------------------------------------------------------------
#
# PLAT-40. The terminal and the GPUI window open a recording through the
# function above and then each decided on its own what to ask the engine for:
# the terminal asked for the event log, the calltrace and the locals; GPUI
# asked for the locals alone, so its call-trace pane drew "no call trace has
# been loaded" on every recording — the campaign's signature shape, *the
# mechanism works and nothing feeds it*, in the one place two front-ends could
# disagree about it. So the asking lives here, once, and both front-ends call
# it: a pane cannot be fed on one front-end and starved on the other.
#
# TOTAL: each request that the engine declines is recorded as not loaded
# rather than raised, because a front-end that let the refusal escape would
# drop a window or a terminal over a pane that would merely have been empty —
# and the answer SAYS which were loaded, so a caller (and a suite) can tell
# "empty because nothing asked" from "empty because the engine declined".

const
  RecordingCalltraceLevels* = 400
    ## The call STACK's depth cap — the frames `stackTrace` is asked for when
    ## the current call is selected (`selectCurrentCall`) and by the stop
    ## loader's call-stack fallback. A bound on one stack, not a page of a
    ## windowed list.
  RecordingCalltraceDepth* = 200
    ## The call-trace depth a native host pages its own call trace at, until
    ## its pane reports a viewport (Viewport-Driven-Loading V3).

type
  PaneLoad* = object
    ## Which producers ran AND loaded something the store now holds.
    events*: bool
    calltrace*: bool
    locals*: bool
    files*: bool
      ## PLAT-41: the replay file tree holds the recording's source folders.

const
  MaxPayloadListingEntries* = 200_000
    ## The most entries (files and folders) the payload phase reads, over
    ## the whole `files/` store: the scan that finds its files when there is
    ## no `paths.json`, the check that it holds any, and every root's walk
    ## count against it together. Ten times the live walk's
    ## `MaxLiveListingEntries`, so far above a real payload; it is there so a
    ## store that is not what a recorder writes (an imported or shared trace
    ## folder) cannot keep the open busy without end.
  PayloadListingBudget* = initDuration(seconds = 5)
    ## The payload phase's time budget, one for all of the above. The phase
    ## runs while the recording opens, on the front-end's main thread.
  PayloadDeadlineEvery = 256
    ## Inside one folder the deadline is read every this many entries, not
    ## only when the folder is entered: one folder can hold a million
    ## entries, and each symlinked one costs `walkDir` a `stat`.

var payloadClock*: proc(): MonoTime {.nimcall, gcsafe.} = nil
  ## TEST SEAM, nil in the product: the clock the payload phase reads
  ## (`getMonoTime` when nil). It lets `test_recording_file_tree_live` make
  ## the deadline pass at a chosen read, so a check INSIDE one folder's loop
  ## is seen apart from the check made when the folder is entered.

proc payloadNow(): MonoTime =
  if payloadClock.isNil: getMonoTime() else: payloadClock()

type
  PayloadWalk = object
    ## The bounds the payload phase shares across its scans and roots, and
    ## whether it stopped at one of them. Once stopped it stays stopped.
    deadline: MonoTime
    maxEntries: int
    entries: int
    stopped: bool

proc payloadWalk(budget = PayloadListingBudget;
                 maxEntries = MaxPayloadListingEntries): PayloadWalk =
  PayloadWalk(deadline: payloadNow() + budget, maxEntries: maxEntries)

proc entering(walk: var PayloadWalk): bool =
  ## Whether a folder may be read: false (and the walk stopped) once it has
  ## stopped or its deadline has passed.
  if not walk.stopped and payloadNow() > walk.deadline:
    walk.stopped = true
  not walk.stopped

proc counted(walk: var PayloadWalk): bool =
  ## Counts one entry read; false (and the walk stopped) when it is past the
  ## cap, or, every `PayloadDeadlineEvery` entries, past the deadline.
  inc walk.entries
  if walk.entries > walk.maxEntries or
      (walk.entries mod PayloadDeadlineEvery == 0 and
       payloadNow() > walk.deadline):
    walk.stopped = true
  not walk.stopped

proc listedEntry(dir, relative: string; walk: var PayloadWalk): FilesystemEntryNode =
  ## One folder of the trace's `files/` store, recursively: folders first,
  ## then files, each group sorted — a stable order a reader can scan.
  ##
  ## BOUNDED (codetracer-pm issue 2026-12-02): the store is data the
  ## recording brought with it, not trusted to be loop-free. A SYMLINKED
  ## folder is not entered and not listed — a recorder copies files into the
  ## store, so a link there can only lead back into the store (a loop: every
  ## extra link multiplied the folders walked, and the open did not return)
  ## or out of it. A symlinked FILE is one row, as before: it cannot loop.
  ## The walk stops at `walk`'s cap or deadline (`entering`, `counted`) and
  ## sets `walk.stopped`; the caller says so on the root's row.
  let name = relative[relative.rfind('/') + 1 .. ^1]
  result = FilesystemEntryNode(text: name, path: "/" & relative,
                               isFolder: true, isExpanded: true)
  if not walk.entering():
    return
  var folders, files: seq[string] = @[]
  for kind, path in walkDir(dir):
    if not walk.counted():
      break
    let leaf = path.extractFilename
    case kind
    of pcDir: folders.add leaf
    of pcLinkToDir: discard   # never entered: see above
    of pcFile, pcLinkToFile: files.add leaf
  folders.sort()
  files.sort()
  for f in folders:
    if walk.stopped:
      break
    result.children.add listedEntry(dir / f, relative & "/" & f, walk)
  for f in files:
    result.children.add FilesystemEntryNode(text: f,
                                            path: "/" & relative & "/" & f)

proc payloadStoreReadable(store: string): bool =
  ## Whether `<trace>/files` is a folder the payload phase may read: a real
  ## folder, not a symlink. `dirExists` follows a link, and a store that is
  ## one (an imported or shared trace folder's `files` -> elsewhere) would
  ## list whatever it points at; it is treated as no store at all.
  not symlinkExists(store) and dirExists(store)

proc storedSourcePaths(store: string; walk: var PayloadWalk;
                       firstOnly = false): seq[string] =
  ## Every file of the trace's `files/` store, as a path relative to it, in a
  ## stable order — the desktop's own fallback when a trace folder carries no
  ## `paths.json` (`index/files.loadFilenames`: the `files/` payload, read
  ## relative to its root). `firstOnly`: stop at the first file found.
  ##
  ## What `walkDirRec`'s defaults read — regular files, no symlinked folder
  ## entered — within `walk`'s cap and deadline; a stop sets `walk.stopped`
  ## and returns what was found so far. A symlinked store is not read
  ## (`payloadStoreReadable`).
  if not payloadStoreReadable(store):
    return
  var pending = @[""]
  while pending.len > 0:
    let rel = pending.pop()
    if not walk.entering():
      break
    for kind, leaf in walkDir(if rel.len == 0: store else: store / rel,
                              relative = true):
      if not walk.counted():
        break
      let path = if rel.len == 0: leaf else: rel & "/" & leaf
      case kind
      of pcDir: pending.add path
      of pcFile:
        result.add path.replace('\\', '/')
        if firstOnly:
          return
      else: discard
    if walk.stopped:
      break
  result.sort()

proc payloadRootListed(store, root: string): bool
  ## Forward-declared; defined below.

proc recordedSourcePaths(traceFolder: string;
                         walk: var PayloadWalk): seq[string] =
  ## The recording's source paths: its `paths.json`, else its `files/`
  ## store's own listing (the desktop's `loadFilenames` fallback). Falls
  ## back to the store listing when the store holds none of the roots
  ## `paths.json` names (#892): when the sidecar holds only absolute paths
  ## (from the recording host), which `sourceFolderRootsOf` skips, and also
  ## when what survives that filter is not in the store (a bare `trace.bin`
  ## is a root of its own). The store then carries the sources under their
  ## relative paths. A store that holds one of the roots keeps `paths.json`
  ## authoritative, and an empty or unreadable store keeps it too: the live
  ## phase then reads the sidecar's paths.
  let pathsFile = traceFolder / "paths.json"
  if fileExists(pathsFile):
    try:
      for p in parseJson(readFile(pathsFile)): result.add p.getStr("")
    except CatchableError:
      result = @[]
  let store = traceFolder / "files"
  let roots = sourceFolderRootsOf(result)
  var held = false
  if payloadStoreReadable(store):
    for root in roots:
      if payloadRootListed(store, root):
        held = true
        break
  if not held:
    let stored = storedSourcePaths(store, walk)
    if stored.len > 0 or roots.len == 0:
      result = stored

proc payloadHoldsAnything(store: string; walk: var PayloadWalk): bool =
  ## Whether the trace's `files/` store holds at least one file, within
  ## `walk`'s bounds: false when it stopped first (`walk.stopped` says so).
  storedSourcePaths(store, walk, firstOnly = true).len > 0

proc payloadRootInStore(store, root: string): bool =
  ## Whether the store root `root` (relative, from `paths.json`) is a path
  ## INSIDE the store: no empty, `.` or `..` component (`../x` would name
  ## the trace folder's own `x`), and no symlinked folder on the way to it.
  ## The root's own last component is checked by the caller: a symlinked
  ## folder there is skipped, a symlinked file is one row.
  let parts = root.split('/')
  var at = store
  for i, part in parts:
    if part.len == 0 or part == "." or part == "..":
      return false
    at = at / part
    if i < parts.high and symlinkExists(at):
      return false
  true

proc payloadRootListed(store, root: string): bool =
  ## Whether the store root `root` gives `recordingFileTree` a row: a path
  ## inside the store (`payloadRootInStore`) that names a file there, or a
  ## folder that is not a symlink.
  if not payloadRootInStore(store, root):
    return false
  let dir = store / root
  fileExists(dir) or (not symlinkExists(dir) and dirExists(dir))

const
  MinLiveRootDepth* = 2
    ## The fewest path components a live root may have (`/usr` has one,
    ## `/opt/project` two): a recording that names a folder right below the
    ## disk's root names a system folder, not its sources. Counted on the
    ## path `liveComparablePath` gives, so macOS's `/private/tmp` counts as
    ## the `/tmp` it is.
  MaxLiveRoots* = 16
    ## The most live roots one recording is listed from. Rule 5's roots are
    ## a program's source folders, a handful; the metadata naming them is
    ## untrusted, and every root costs a `realpath`, a `stat` and a walk
    ## while the recording opens. The roots past it are not listed, and the
    ## last listed row says so (`LiveListingLimitNote`).
  MaxLiveRootCandidates* = 512
    ## The most distinct recorded FOLDERS the roots are derived from. The
    ## recorded paths are reduced to one path per folder first (a set, linear
    ## in the paths), and the derivation (`importedTraceTreeRoots`) sees at
    ## most this many: its own steps are not all linear, and a recording can
    ## name 100,000 folders. The folders past it are dropped, in recording
    ## order, and the cut is reported like `MaxLiveRoots`'.
  LiveListingLimitNote* = " (listing stopped at the limit)"
    ## Appended to a live root's row when its walk stopped at the file cap
    ## or a budget, or to the last root's row when roots were cut: the cap
    ## is REPORTED, not silent (`edit_host`'s header), because a tree missing
    ## files without saying so is a tree a user will conclude does not
    ## contain them. The terminal and GPUI both draw a row's `text`, so both
    ## say it.

var liveWalkProbe*: proc(root: string; bounds: ListingBounds) {.nimcall, gcsafe.} = nil
  ## TEST SEAM, nil in the product: called with each live walk's root and
  ## the bounds it is handed, right before `listProjectFiles` runs. It lets
  ## `test_recording_file_tree_live` see that the walk gets the production
  ## budgets (`liveListingBounds`: a zeroed `MaxLiveListingEntries` or a
  ## `default(MonoTime)` deadline means "no bound", which no listing result
  ## shows) and that every root shares one deadline.

proc realPathOf(path: string): string =
  ## `path` with every symlink resolved, without a trailing separator; ""
  ## when it does not exist.
  try:
    result = expandFilename(path)
  except OSError:
    return ""
  while result.len > 1 and result[^1] in {'/', '\\'}:
    result.setLen(result.len - 1)

proc liveComparablePath*(path: string; darwin = defined(macosx)): string =
  ## `path` (absolute, symlinks already resolved) spelled the way the
  ## refusals compare it. On macOS one folder has two spellings that
  ## resolving symlinks does not unify:
  ##
  ## - the Data volume is FIRMLINKED at `/System/Volumes/Data`, so
  ##   `/System/Volumes/Data/Users/me` is `/Users/me` (a firmlink is not a
  ##   symlink: `realpath` keeps either spelling);
  ## - `/etc`, `/tmp` and `/var` are symlinks to `/private/etc`,
  ##   `/private/tmp` and `/private/var`, so after `realpath` the system's
  ##   `/tmp` is two levels deep and would pass `MinLiveRootDepth`.
  ##
  ## So on macOS a leading `/System/Volumes/Data` is dropped, and then a
  ## leading `/private` before `etc`, `tmp` or `var`. Elsewhere the path is
  ## returned as it is. A pure function (`darwin` is a parameter) so both
  ## forms are tested on every platform.
  result = path
  if not darwin:
    return
  const data = "/System/Volumes/Data"
  if result == data:
    return "/"
  if result.startsWith(data & "/"):
    result = result[data.len .. ^1]
  for system in ["etc", "tmp", "var"]:
    let aliased = "/private/" & system
    if result == aliased or result.startsWith(aliased & "/"):
      return result["/private".len .. ^1]

proc liveHomeFolder(): string =
  ## The user's home folder, resolved and spelled as `liveRootRefusal`
  ## compares roots; "" when it cannot be resolved.
  let home = realPathOf(getHomeDir())
  if home.len > 0: liveComparablePath(home) else: ""

proc liveRootCheck(root, home: string): tuple[refusal, real: string] =
  ## `liveRootRefusal`, with the resolved folder it accepted: the walk runs
  ## THERE (`liveEntry`), not at `root`, which can be a symlink re-pointed
  ## between this check and the walk. `home` is `liveHomeFolder()`, resolved
  ## once per tree.
  # POSIX only: a root must start at "/". `C:/x` is "absolute" to
  # `isAbsoluteTraceSourcePath` (a Windows recording's path), and here it
  # would resolve against the current folder, as `../x` would.
  if root.len == 0 or root[0] != '/':
    return ("not an absolute path on this system", "")
  let real = realPathOf(root)
  if real.len == 0 or not (dirExists(real) or fileExists(real)):
    return ("not an existing folder or file here", "")
  if fileExists(real):
    return ("", real)
  let compared = liveComparablePath(real)
  if compared == "/":
    return ("the disk's root", "")
  if home.len > 0 and (compared == home or home.startsWith(compared & "/")):
    return ("the home folder or a folder above it", "")
  var depth = 0
  for part in compared.split('/'):
    if part.len > 0: inc depth
  if depth < MinLiveRootDepth:
    return ("fewer than " & $MinLiveRootDepth & " levels below the disk's root", "")
  ("", real)

proc liveRootRefusal*(root: string): string =
  ## Why `root`, a folder the RECORDING's metadata names, is not walked;
  ## "" when it may be. The metadata is untrusted input, and the walk runs
  ## synchronously while the recording opens, so a root is refused when it
  ## is:
  ##
  ## - not absolute on this POSIX system (`../../..` or `C:/x` would
  ##   resolve against whatever folder the front-end was started in);
  ## - not an existing folder or file here (a `stat`: nothing checks that
  ##   it is on the same disk or a local one);
  ## - the disk's root, the user's home folder or a folder above it, or a
  ##   folder fewer than `MinLiveRootDepth` levels deep — after symlinks
  ##   are resolved (a link to `/` is `/`) and macOS's second spellings are
  ##   unified (`liveComparablePath`: `/private/tmp` is `/tmp`,
  ##   `/System/Volumes/Data/Users/me` is `/Users/me`).
  ##
  ## A lone existing FILE (rule 5's "program") is one row and is not walked.
  liveRootCheck(root, liveHomeFolder()).refusal

type
  LiveRoot = object
    root: string   ## the recording's spelling: the rows' paths
    real: string   ## the resolved folder or file that was checked: walked

proc reducedTracePaths(paths: seq[string]; deadline: MonoTime;
                       cut: var bool): seq[string] =
  ## `paths` reduced to the first path of each distinct folder, at most
  ## `MaxLiveRootCandidates` folders, in recording order. Every step of the
  ## root derivation reads a path only for its folder (and whether that
  ## folder lies in the working directory), so the roots it derives are the
  ## same — but the untrusted list it is handed is bounded. Linear in
  ## `paths`; stops at `deadline` too. Sets `cut` when it dropped a folder.
  var folders = initHashSet[string]()
  for i, path in paths:
    if (i and 4095) == 4095 and getMonoTime() > deadline:
      cut = true
      return
    let resolved = resolveDotSegments(path)
    let slash = resolved.rfind('/')
    let folder = if slash < 0: "" else: resolved[0 ..< slash]
    if folders.containsOrIncl(folder):
      continue
    if folders.len > MaxLiveRootCandidates:
      cut = true
      return
    result.add path

proc liveSourceRoots(traceFolder: string; recorded: seq[string];
                     deadline: MonoTime; cut: var bool): seq[LiveRoot] =
  ## **Filesystem-Pane.md §Roots, rule 5**: the folders on THIS disk a
  ## recording whose payload holds nothing at all is listed from —
  ## `trace_source_paths.importedTraceTreeRoots`, the desktop's rule, fed
  ## from the recording's own metadata (`readTraceFolderMeta`: a container's
  ## `meta.dat` and path table, or a materialized recording's sidecars):
  ##
  ## - the recorded paths' folders resolved against the working directory;
  ## - else the recorded source folders: the outermost folders of the
  ##   ABSOLUTE recorded paths (the folder set `ct` imports a recording's
  ##   `source_folders` from, without its git-root widening, which would
  ##   list a whole checkout — the GitHub #785 shape);
  ## - else the program, or the working directory (the desktop's
  ##   `fallbackLiveSourceFolders`).
  ##
  ## Only roots that exist here are kept: a recording made on another machine
  ## still gets an empty tree, and the pane says so instead of guessing. And
  ## only roots `liveRootRefusal` accepts: the metadata is untrusted, and a
  ## root at `/`, at the home folder or relative to the current folder is
  ## not walked.
  ##
  ## BOUNDED: the paths are reduced first (`reducedTracePaths`), at most
  ## `MaxLiveRoots` roots are kept, and the per-root `realpath` and `stat`
  ## stop at `deadline`, the one the walks share. Any of those cuts sets
  ## `cut`. NOT bounded, and said here rather than implied: reading and
  ## parsing the metadata (linear in its size), and one blocking `stat` or
  ## `realpath` — a root on a hung network or FUSE mount blocks in the
  ## kernel, and the deadline is checked between calls, not during one.
  var meta: CtfsMetaDat
  try:
    meta = readTraceFolderMeta(traceFolder)
  except CatchableError:
    return
  let tracePaths = reducedTracePaths(
    if recorded.len > 0: recorded else: meta.paths, deadline, cut)
  var input = ImportedTraceTreeInputs(workdir: meta.workdir,
                                      tracePathsRead: tracePaths.len > 0,
                                      tracePaths: tracePaths)
  var absoluteFolders: seq[string] = @[]
  for path in tracePaths:
    if isAbsoluteTraceSourcePath(path):
      absoluteFolders.add resolveDotSegments(path).parentDir
  input.recordedSourceFolders = outermostSourceRoots(absoluteFolders)
  let program =
    if meta.program.len == 0 or isAbsoluteTraceSourcePath(meta.program):
      meta.program
    elif meta.workdir.len > 0: meta.workdir / meta.program
    else: ""
  if program.len > 0 and fileExists(program):
    input.liveFallback.add program
  elif meta.workdir.len > 0 and dirExists(meta.workdir):
    input.liveFallback.add meta.workdir
  let roots = importedTraceTreeRoots(input, proc(root: string): bool = false)
  var resolved: seq[string] = @[]
  for root in roots:
    resolved.add resolveDotSegments(root)
  let home = liveHomeFolder()
  for root in outermostSourceRoots(resolved):
    if result.len >= MaxLiveRoots or getMonoTime() > deadline:
      cut = true
      break
    let checked = liveRootCheck(root, home)
    if checked.refusal.len == 0:
      result.add LiveRoot(root: root, real: checked.real)

proc liveEntry(live: LiveRoot; deadline: MonoTime): FilesystemEntryNode =
  ## One live root: a folder walked with the live limits
  ## (`project_listing.liveListingBounds`: the skipped directories, the file
  ## cap, no symlinked folder entered, the entry and time budgets); or a lone
  ## file. A walk that stopped at a limit says so on the root's own row
  ## (`LiveListingLimitNote`).
  ##
  ## The walk starts at `live.real`, the folder `liveRootCheck` accepted:
  ## walking `live.root` would resolve its symlinks a second time, and a
  ## link re-pointed after the check (at `/`, at the home folder) would be
  ## walked. The rows keep the recording's spelling (`live.root`), the paths
  ## the recording and its debugger name the files by. What this does NOT
  ## close: a folder ON the resolved path swapped for a symlink after the
  ## check is still followed when the walk opens it (that needs an
  ## `openat(O_NOFOLLOW)` per component, which `listProjectFiles` does not
  ## do); the walk inside it still enters no symlinked folder and stops at
  ## the shared deadline.
  if fileExists(live.real):
    return FilesystemEntryNode(text: live.root.extractFilename, path: live.root)
  let bounds = liveListingBounds(deadline)
  if not liveWalkProbe.isNil:
    liveWalkProbe(live.real, bounds)
  let listing = listProjectFiles(live.real, bounds)
  result = projectTreeOf(live.root, listing.files)
  result.isExpanded = true
  if listing.truncated:
    result.text.add LiveListingLimitNote

proc recordingFileTree*(traceFolder: string;
                        liveBudget = LiveListingBudget;
                        payloadBudget = PayloadListingBudget;
                        payloadMaxEntries = MaxPayloadListingEntries;
                        readsNamedFolders = false): FilesystemEntryNode =
  ## **The replay session's file tree**: the recording's own source folders,
  ## derived from its `paths.json` by the rule the desktop's Files pane uses
  ## (`trace_source_paths.sourceFolderRootsOf`), each listed from the trace's
  ## `files/` store.
  ##
  ## A trace folder need not HAVE a `paths.json`: that sidecar is written
  ## when a container is materialised or imported, and a folder straight out
  ## of `ct record` holds the container and its `files/` store only. Then the
  ## store itself is the list of recorded sources — the desktop's
  ## `loadFilenames` fallback — so a recording whose sources span several
  ## folders (a runner in one place, the package it imports in another)
  ## lists every one of them instead of an empty tree.
  ##
  ## A recording whose store holds NOTHING (GitHub #892: GPUI said "no source
  ## files have been loaded for this recording") is listed from the live
  ## disk, by Filesystem-Pane.md §Roots rule 5 (`liveSourceRoots`). The tree
  ## stays empty only when none of those folders exists here — the pane then
  ## reports rather than guessing at a disk — or when `readsNamedFolders` is
  ## false: the folders are the ones the recording names, and they are listed
  ## only for a recording the record command made on this machine
  ## (`ownRecordingAt`, which the session's open passes).
  ##
  ## `liveBudget` is the live phase's time budget; the product never passes
  ## it (`LiveListingBudget`). A test passes a spent one to see that the
  ## roots' own checks stop at the deadline, not only the walks.
  ##
  ## The payload phase is bounded too (codetracer-pm issue 2026-12-02): no
  ## symlinked folder is entered — inside the store, nor on the way to a
  ## root, and a root that climbs out with `..` is not listed
  ## (`payloadRootInStore`) — and one time budget (`payloadBudget`) and one
  ## entry cap (`payloadMaxEntries`) cover the whole phase: the scan of the
  ## store when there is no `paths.json`, every root's walk, and the check
  ## that the store holds anything. Where it stopped, the tree says so: on
  ## the row of the root being walked (the roots after it are not walked),
  ## or on the tree itself when it stopped before any row. The product never
  ## passes either; a test passes a spent budget or a small cap.
  result = FilesystemEntryNode(text: "source folders", isFolder: true,
                               isExpanded: true)
  let store = traceFolder / "files"
  var walk = payloadWalk(payloadBudget, payloadMaxEntries)
  let recorded = recordedSourcePaths(traceFolder, walk)
  # Without a store there is nothing to look up: a `paths.json` of 100,000
  # folders would otherwise cost 100,000 `stat`s of a folder that is not
  # there before the live phase and its budget begin. A store that is a
  # symlink is not one (`payloadStoreReadable`).
  if payloadStoreReadable(store):
    for root in outermostSourceRoots(sourceFolderRootsOf(recorded)):
      if not payloadRootInStore(store, root):
        continue
      let dir = store / root
      if symlinkExists(dir):
        # Checked before `dirExists`, which follows the link: a symlinked
        # folder is neither entered nor listed; a symlinked file is one row,
        # as it is inside a folder.
        if fileExists(dir):
          result.children.add FilesystemEntryNode(text: root.extractFilename,
                                                  path: "/" & root)
      elif dirExists(dir):
        var entry = listedEntry(dir, root, walk)
        if walk.stopped:
          # The walk stopped here, or before (the store's own scan): this
          # row says the tree is partial, and no later root is walked.
          entry.text.add LiveListingLimitNote
          result.children.add entry
          break
        result.children.add entry
      elif fileExists(dir):
        result.children.add FilesystemEntryNode(text: root.extractFilename,
                                                path: "/" & root)
  if result.children.len == 0 and walk.stopped:
    # Stopped before any row: whether the payload holds anything is not
    # known, so the live phase does not run in its place.
    result.text.add LiveListingLimitNote
    return
  if result.children.len == 0 and not payloadHoldsAnything(store, walk):
    if walk.stopped:
      result.text.add LiveListingLimitNote
      return
    if not readsNamedFolders:
      return
    # ONE time budget for the whole live phase — the roots' `realpath`s and
    # `stat`s and every root's walk together: it bounds the open, which runs
    # on the front-end's main thread (after the terminal's first frame).
    let deadline = getMonoTime() + liveBudget
    var cut = false
    for live in liveSourceRoots(traceFolder, recorded, deadline, cut):
      result.children.add liveEntry(live, deadline)
    if cut:
      # Roots were dropped: the last row says the list is partial, or, with
      # no row at all, the container does.
      if result.children.len > 0:
        if not result.children[^1].text.endsWith(LiveListingLimitNote):
          result.children[^1].text.add LiveListingLimitNote
      else:
        result.text.add LiveListingLimitNote


# ---------------------------------------------------------------------------
# PLAT-57: Find in Files on the native front-ends
# ---------------------------------------------------------------------------

const NotOwnSearchReason* =
  "this recording was not made by ct record on this machine and holds no " &
  "copies of its sources, so there is nothing of it to search"

proc recordingSearchScope*(traceFolder: string;
                           readsNamedFolders = false): FindInFilesScope =
  ## What Find in Files reads for this recording — the runner's
  ## `findInFilesScope`, the desktop's rule: the recording's `files/` store
  ## (every recording the native front-ends open is read from it), else its
  ## source folders. The store's own scan (no `paths.json`) is bounded as
  ## the file tree's is (`payloadWalk`).
  ## A store that is a symlink is not searched, nor anything named from it:
  ## the scope is empty and says why. The source folders the recording names
  ## are searched only with `readsNamedFolders` (a recording the record
  ## command made on this machine, `ownRecordingAt`); without it a recording
  ## with no store searches nothing, and says why.
  let store = traceFolder / "files"
  if symlinkExists(store):
    return findInFilesScope("", preferStore = false, [])
  if not readsNamedFolders and not dirExists(store):
    result = findInFilesScope("", preferStore = false, [])
    result.reason = NotOwnSearchReason
    return
  var walk = payloadWalk()
  findInFilesScope(store, preferStore = true,
                   sourceFolderRootsOf(recordedSourcePaths(traceFolder, walk)))

var nativeFindInFiles* = newFindInFilesService()
  ## The process's one runner service: a front-end runs one search at a
  ## time, and a new one cancels the one in flight. The host's loop pumps it.

proc wireFindInFiles*(vm: SearchResultsVM; scope: proc(): FindInFilesScope) =
  ## Hand `vm`'s searches to the shared runner: each runs over `scope()` and
  ## streams its batches into `vm`, which drops any that are not its latest.
  if vm.isNil:
    return
  vm.onSearch = proc(runId: int; query: string; options: TextMatchOptions) =
    discard nativeFindInFiles.search(runId, query, options, scope(),
      proc(b: FindInFilesBatch) =
        discard vm.acceptBatch(b.runId, b.rows, b.done, b.note))

proc expandAllFolders*(vm: FilesystemVM) =
  ## PLAT-50: mark every folder of `vm`'s tree expanded.
  if vm.isNil:
    return
  var paths = initHashSet[string]()
  proc walk(n: FilesystemEntryNode) =
    if n.isFolder:
      paths.incl n.path
    for c in n.children:
      walk(c)
  walk(vm.rootEntry.val)
  vm.setExpandedPaths(paths)

proc loadRecordingPanes*(s: HeadlessDebugSession;
                         raiseOnStall = false): PaneLoad =
  ## The per-RECORDING facts, asked once at open: the event log's size and
  ## the recording's extent, whether there is a call trace, and the
  ## recording's functions (the omnibar's symbols). The ROWS are not loaded
  ## here: each pane asks for the window it shows when it is drawn
  ## (Viewport-Driven-Loading V2). This returns what arrived.
  ##
  ## ONE ROW IS ENOUGH TO LEARN THE EXTENT: every event row carries the
  ## recording's `maxRRTicks` (CTUI-8: the timeline's bounds come from it),
  ## and `ct/event-load` answers the whole log's `total` with any window. A
  ## one-row call-trace section likewise answers `totalCallsCount`. These
  ## replaced reading 4096 events and a 400 x 200 call trace at open.
  ##
  ## `raiseOnStall`: A STALL IS NOT A DECLINE. A request the engine answers
  ## with a refusal is recorded as not loaded, as this section's header says.
  ## With `raiseOnStall`, an engine that answers NOTHING for a whole read
  ## budget (`DapStalledError`) is raised instead, because swallowing it makes
  ## the next request wait out the budget again — one budget per request
  ## before a run that will never get an answer says so — and reports a
  ## silent engine as a recording with empty panes. Both native front-ends
  ## pass it and report the stall by name: GPUI in `gpui/main.nim`, the
  ## terminal through `tui_session.learnExtent`, which raises it as
  ## `EngineStalledAfterOpenError` for its four call sites to report (§8b:
  ## one budget, then `ExitEngineStalled` worded as a stall after the open).
  ## The default is kept for suites that read what loaded on a real engine.
  let store = s.session.store
  try:
    discard s.requestAndLoadEventLog(start = 0, count = 1)
    result.events = store.eventLog.rows.val.len > 0
  except DapStalledError:
    if raiseOnStall: raise
  except CatchableError:
    result.events = false
  try:
    s.requestAndLoadCalltrace(height = 1, depth = RecordingCalltraceDepth)
    result.calltrace = store.calltrace.totalCallsCount.val > 0'u64
  except DapStalledError:
    if raiseOnStall: raise
  except CatchableError:
    result.calltrace = false
  try:
    store.applySymbolsResponse(s.sendRawDapRequest("ct/load-symbols"))
    discard s.drainEvents()
  except DapStalledError:
    if raiseOnStall: raise
  except CatchableError:
    discard
  # PLAT-41: the recording's own source tree, read off the trace folder — a
  # host concern, which is why it is here and not in the ViewModel layer.
  let files = s.session.fileTreeVM
  if not files.isNil:
    files.setRoot(recordingFileTree(s.tracePath,
      readsNamedFolders = ownRecordingAt(s.tracePath)))
    result.files = files.rootEntry.val.children.len > 0
    # PLAT-50: BOTH NATIVE TREES OPEN FULLY EXPANDED, as they have always
    # listed it (every root and file of a multi-root recording —
    # `test_recording_file_tree`); from there a click collapses or expands a
    # folder through the VM (`FilesystemVM.toggleExpanded`, the desktop's
    # Files click), which the terminal's rows and GPUI's view follow.
    expandAllFolders(files)

proc selectCurrentCall*(s: HeadlessDebugSession) =
  ## PLAT-49 part B: select the call the debugger is in, as the desktop does
  ## on every move (`CalltraceComponent.onCompleteMove` -> `selectEntry`) —
  ## `calltrace_vm.currentCallOf` over the section held, the stop's tick and
  ## its call stack, through `currentCallInSectionOf`: never a call that has
  ## returned (codetracer#845: a collapsed parent hides the current call),
  ## and, when the section cannot show its answer has not returned, only the
  ## call the engine's `currentCallLineIndex` names too. Otherwise nothing
  ## is selected.
  let vm = s.session.calltraceVM
  let calltrace = s.session.store.calltrace
  let lines = calltrace.lines.val
  if vm.isNil or lines.len == 0:
    return
  var names: seq[string] = @[]
  try:
    let response = s.sendRawDapRequest("stackTrace", %*{
      "threadId": 1, "startFrame": 0, "levels": RecordingCalltraceLevels})
    discard s.drainEvents()
    for f in response{"body", "stackFrames"}.getElems:
      names.add f{"name"}.getStr("")
  except CatchableError:
    return
  # The lines carry their trace index (`startCallLineIndex + i`), the
  # numbering of `totalCallsCount` and `currentCallLineIndex` too.
  let reachesEnd =
    lines[^1].index + 1 >= calltrace.totalCallsCount.val.int64
  vm.selectEntry(currentCallInSectionOf(lines, s.getCurrentRRTicks(), names,
    reachesEnd, calltrace.currentLineIndex.val))

proc loadStopPanes*(s: HeadlessDebugSession): PaneLoad =
  ## The per-STOP producers — the values in scope where the debugger now is
  ## (the state pane and the editor's inline values), the flow window (the
  ## editor's flow overlay and the flow pane) and the PLAT-47 call stack
  ## fallback — through the SDK's stop loader, the one per-stop loader
  ## of every front-end. Each is asked once per stop; the stdio transport's
  ## answers are applied when the platform callbacks are drained, below.
  let loader = s.sdk.stops
  loader.loadStop()
  drainPlatformCallbacks()
  result.locals = loader.status[spLocals].val == plsApplied

proc stdoutIsTerminal*(): bool =
  ## Whether standard output is a terminal.
  ##
  ## `isatty` is in `std/posix`, which is exactly the kind of import the
  ## `app/` layer may not make — the question "am I attached to a terminal" is
  ## the definition of a host concern. CTUI-11 builds capability negotiation on
  ## top of this; CTUI-0 uses it to decide whether `main.nim` may assume a
  ## screen.
  isatty(STDOUT_FILENO) == 1
