## The launcher stops the dispatcher IT started, and nothing that merely shares
## the dispatcher's name.
##
## `stopCoreProcess(process, recordCore = true)` is how `ct` ends a dispatcher
## it recorded under rr: `process` is rr, and the dispatcher (`replay-server`)
## is the child rr started. rr itself must keep running, so the dispatcher is
## interrupted on its own and rr finishes the recording.
##
## It used to do that with `killall -SIGINT replay-server`, which interrupts
## every process called `replay-server` that the user owns — another
## CodeTracer's dispatcher on the same host, another agent session's replay,
## anything that happens to carry the name. These cases plant exactly that
## bystander, a `replay-server` the launcher did not start, and require it to
## survive while the launcher's own dispatcher is stopped.
##
## THE PROCESSES ARE COPIES OF THIS BINARY. The kernel names a process after
## the file it executes (`/proc/<pid>/comm` on Linux, `p_comm` on macOS), and
## that name is what `killall` and `pkill` without `-f` match. A copy of this
## test binary called `replay-server`, started with `--park`, is therefore a
## process named `replay-server` on both systems, which a copy of `sleep` is
## not where coreutils is one multi-call binary (Nix). `--fake-rr` makes a copy
## stand in for rr: it starts the dispatcher as ITS child, waits for it and
## writes down how the dispatcher ended. Every helper is started directly, not
## from a shell's `&`, which would leave SIGINT ignored in it and turn a
## delivered interrupt into one that does nothing.
##
## ISOLATION. A launcher that went back to signalling by name would, while this
## suite runs, signal every `replay-server` on the host. So on Linux the suite
## re-executes itself in a private PID namespace (`unshare --user
## --map-root-user --pid --fork --mount-proc`), where `/proc` — and therefore
## any name-based kill — sees only the suite's own processes, and where ending
## the namespace's first process ends every helper with it. Where no namespace
## can be made (macOS, a host that forbids unprivileged user namespaces) it
## runs in place and says so.
##
## Run with the lane's flags:
##   bash ci/lib/run-nim-test-lane.sh ct-cli-units --file src/ct/launch/cleanup_test.nim

import std/[os, osproc, strtabs, strutils, tempfiles, times, unittest]

when defined(posix):
  import std/posix

import ./cleanup
import ../../common/assertion_tally

var countedAssertions = 0
  ## Every `ck` below; the file declares the total at its end.

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  ParkFlag = "--park"
    ## Helper mode: sleep until killed, or until `ParkSeconds` pass.
  FakeRrFlag = "--fake-rr"
    ## Helper mode: `--fake-rr <dispatcher> <marker>`, see `runFakeRr`.
  IsolatedEnv = "CT_CLEANUP_TEST_ISOLATED"
    ## Set in the namespaced re-execution, so it does not re-execute again.
  ParkSeconds = 120
    ## A helper this suite loses track of ends on its own within this time.
  DispatcherName = "replay-server"

proc runFakeRr(dispatcherExe, marker: string) {.noreturn.} =
  ## Stands in for rr: the dispatcher is its child, it waits for it, and it
  ## writes the dispatcher's exit status (128 + signal for a signal death, as
  ## a shell reports it) to `marker`. If this process itself is interrupted
  ## it dies without writing, which the cases read as "rr was signalled".
  let dispatcher = startProcess(dispatcherExe, args = @[ParkFlag],
                                options = {poParentStreams})
  let status = dispatcher.waitForExit()
  dispatcher.close()
  writeFile(marker & ".tmp", $status)
  moveFile(marker & ".tmp", marker)
  quit(0)

proc canIsolate(unshare: string): bool =
  ## Whether a private user + PID namespace can be made here at all.
  if unshare.len == 0:
    return false
  let probe = execCmdEx(quoteShellCommand([unshare, "--user", "--map-root-user",
                                           "--pid", "--fork", "--mount-proc",
                                           "true"]))
  probe.exitCode == 0

proc restoreDefaultSignals() =
  ## A helper is this binary, so it carries the handlers `cleanup.nim`
  ## installs for `ct` (SIGINT runs `cleanup()` and exits 1). A helper must
  ## end the way a process without them does — by the signal, so the status
  ## says which one arrived.
  when defined(posix):
    discard signal(SIGINT, SIG_DFL)
    discard signal(SIGTERM, SIG_DFL)

when isMainModule:
  let params = commandLineParams()
  if params.len >= 1 and params[0] == ParkFlag:
    restoreDefaultSignals()
    sleep(ParkSeconds * 1000)
    quit(0)
  if params.len >= 3 and params[0] == FakeRrFlag:
    restoreDefaultSignals()
    runFakeRr(params[1], params[2])
  when defined(linux):
    if getEnv(IsolatedEnv) != "1":
      let unshare = findExe("unshare")
      if canIsolate(unshare):
        putEnv(IsolatedEnv, "1")
        let argv = @[unshare, "--user", "--map-root-user", "--pid", "--fork",
                     "--mount-proc", getAppFilename()] & params
        let cargv = allocCStringArray(argv)
        discard execv(unshare.cstring, cargv)
        # execv returns only on failure; fall through and run in place.
        deallocCStringArray(cargv)
      echo "cleanup_test: no private PID namespace here; running in place"

proc stageAs(dir, name: string): string =
  ## A copy of this binary at `dir/name`: started, it is a process the kernel
  ## calls `name`.
  result = dir / name
  copyFile(getAppFilename(), result)
  setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec})

proc helperEnv(dir: string): StringTableRef =
  ## This process's environment with the temp directory moved into `dir`: a
  ## helper that is killed runs no exit hook, so whatever scratch directory
  ## its start-up made (`state_isolation.nim`) has to sit where the case's
  ## teardown removes it.
  result = newStringTable(modeCaseSensitive)
  for key, value in envPairs():
    result[key] = value
  createDir(dir / "tmp")
  result["TMPDIR"] = dir / "tmp"

proc park(exe: string): Process =
  startProcess(exe, args = @[ParkFlag], env = helperEnv(exe.parentDir),
               options = {poParentStreams})

proc fakeRr(exe, dispatcherExe, marker: string): Process =
  startProcess(exe, args = @[FakeRrFlag, dispatcherExe, marker],
               env = helperEnv(exe.parentDir), options = {poParentStreams})

proc waitUntil(cond: proc (): bool; timeoutMs: int): bool =
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while true:
    if cond():
      return true
    if epochTime() >= deadline:
      return false
    sleep(25)

proc finish(p: Process) =
  ## End a helper this case started, whatever state it is in.
  if p.running:
    p.kill()
  discard p.waitForExit()
  p.close()

proc childPidsOf(pid: int): seq[int] =
  ## The direct children of `pid`, by parent PID, for waiting until the fake
  ## rr has started its dispatcher.
  when defined(linux):
    for kind, path in walkDir("/proc"):
      if kind != pcDir: continue
      let name = path.extractFilename
      if name.len == 0 or not name.allCharsInSet(Digits): continue
      let stat = try: readFile(path / "stat") except IOError, OSError: ""
      let close = stat.rfind(')')
      if close < 0: continue
      let fields = stat[close + 1 .. ^1].splitWhitespace()
      if fields.len > 1 and fields[1] == $pid:
        result.add parseInt(name)
  else:
    let (output, code) = execCmdEx("pgrep -P " & $pid)
    if code == 0:
      for line in output.splitLines:
        if line.strip.len > 0: result.add parseInt(line.strip)

suite "stopCoreProcess signals the launcher's own processes, not their names":

  var scratch: string
  setup:
    scratch = createTempDir("ct-cleanup-test-", "")
  teardown:
    removeDir(scratch)

  test "rr's dispatcher is interrupted; a bystander named replay-server is not":
    let named = stageAs(scratch, DispatcherName)
    let rrExe = stageAs(scratch, "fake-rr")
    let marker = scratch / "dispatcher-status"
    let bystander = park(named)
    let rr = fakeRr(rrExe, named, marker)
    try:
      # The dispatcher exists before the launcher looks for it.
      ck waitUntil(proc (): bool = childPidsOf(rr.processID).len > 0, 10_000)

      stopCoreProcess(rr, recordCore = true)

      # The dispatcher ended by the interrupt (128 + SIGINT), and rr lived to
      # report it — so rr itself was not interrupted.
      ck waitUntil(proc (): bool = fileExists(marker), 10_000)
      ck fileExists(marker) and readFile(marker).strip == $(128 + SIGINT.int)
      # A name-based kill reaches the bystander in the same instant; give it
      # time to die before declaring that it did not.
      sleep(500)
      ck bystander.running
    finally:
      finish(rr)
      finish(bystander)

  test "with no dispatcher under rr, nothing named replay-server is signalled":
    let named = stageAs(scratch, DispatcherName)
    let rrStandIn = stageAs(scratch, "fake-rr")
    let bystander = park(named)
    # An rr with no dispatcher child: the recording has already ended.
    let rr = park(rrStandIn)
    try:
      stopCoreProcess(rr, recordCore = true)
      sleep(500)
      ck bystander.running
      ck rr.running
    finally:
      finish(rr)
      finish(bystander)

  test "without rr, the process handed over is the one terminated":
    let named = stageAs(scratch, DispatcherName)
    let bystander = park(named)
    let dispatcher = park(named)
    try:
      stopCoreProcess(dispatcher, recordCore = false)
      ck waitUntil(proc (): bool = not dispatcher.running, 10_000)
      ck not dispatcher.running
      ck bystander.running
    finally:
      finish(dispatcher)
      finish(bystander)

whenEveryTestRan "the assertion count is what this file says it is":
  check countedAssertions == 9
  echo "CHECKS: " & $countedAssertions
