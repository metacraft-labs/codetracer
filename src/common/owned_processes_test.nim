## Tests for `owned_processes`: the walks find the processes this test
## started, by parent PID, and nothing else; the signals refuse anything that
## is not provably the process that was found.
##
## The helpers are this binary itself, started with `--park` (wait, then
## exit) or `--parent <n>` (start `n` parked children and wait for them), so
## the suite depends on no tool on the host. A helper this suite loses track
## of exits on its own after `ParkSeconds`.

import std/[algorithm, os, osproc, posix, sequtils, strtabs, strutils,
            tempfiles, times, unittest]
import ./owned_processes
import ./assertion_tally

const
  ParkFlag = "--park"
  ParentFlag = "--parent"
  ParkSeconds = 60

var countedAssertions = 0

template ck(cond: untyped) =
  inc countedAssertions
  check cond

when isMainModule:
  let params = commandLineParams()
  if params.len >= 1 and params[0] == ParkFlag:
    sleep(ParkSeconds * 1000)
    quit(0)
  if params.len >= 2 and params[0] == ParentFlag:
    var children: seq[Process]
    for _ in 1 .. parseInt(params[1]):
      children.add startProcess(getAppFilename(), args = @[ParkFlag],
                                options = {poParentStreams})
    for child in children:
      discard child.waitForExit()
    quit(0)

let scratch = createTempDir("owned-processes-test-", "")
  ## The helpers' temp directory. A helper that is killed runs no exit hook,
  ## so the private state directory every test program makes at start-up
  ## (`state_isolation.nim`) is put where this suite removes it.

proc helperEnv(): StringTableRef =
  result = newStringTable(modeCaseSensitive)
  for key, value in envPairs():
    result[key] = value
  createDir(scratch / "tmp")
  result["TMPDIR"] = scratch / "tmp"

proc waitUntil(condition: proc (): bool; seconds = 10.0): bool =
  let deadline = epochTime() + seconds
  while epochTime() < deadline:
    if condition():
      return true
    sleep(20)
  condition()

proc start(args: seq[string]): Process =
  startProcess(getAppFilename(), args = args, env = helperEnv(),
               options = {poParentStreams})

proc stopTree(root: Process; tree: seq[OwnedProcess]) =
  ## The case's own cleanup: the helpers it started, by the PIDs it found.
  for p in tree:
    discard p.signalOwned(SIGKILL)
  if root.running:
    root.kill()
  discard root.waitForExit()
  root.close()

suite "owned_processes finds and signals only what this program started":
  test "a started tree is found by parent PID, parents before children":
    let root = start(@[ParentFlag, "2"])
    let rootPid = root.processID
    ck waitUntil(proc (): bool =
      descendants(rootPid).len == 2 and
        descendants(rootPid).allIt(childPids(it.pid).len == 0))
    let tree = descendants(rootPid)
    ck tree.len == 2
    ck tree.allIt(it.startTime.len > 0 and it.isRunning)
    ck sorted(childPids(rootPid)) == sorted(tree.mapIt(it.pid))
    ck processName(tree[0].pid) == processName(rootPid)
    ck processName(rootPid).len > 0
    stopTree(root, tree)

  test "a process that is not below the PID is not found":
    let root = start(@[ParentFlag, "1"])
    let bystander = start(@[ParkFlag])
    ck waitUntil(proc (): bool = descendants(root.processID).len == 1)
    let tree = descendants(root.processID)
    ck bystander.processID notin tree.mapIt(it.pid)
    stopTree(root, tree)
    ck bystander.running
    bystander.kill()
    discard bystander.waitForExit()
    bystander.close()

  test "signalOwned refuses a process whose start time is not the one found":
    let parked = start(@[ParkFlag])
    let found = ownedProcess(parked.processID)
    ck found.isRunning
    let reused = OwnedProcess(pid: parked.processID, startTime: "1")
    ck not reused.isRunning
    ck not reused.signalOwned(SIGTERM)
    ck parked.running
    let unknown = OwnedProcess(pid: parked.processID, startTime: "")
    ck not unknown.signalOwned(SIGTERM)
    ck parked.running
    ck found.signalOwned(SIGTERM)
    discard parked.waitForExit()
    ck not found.isRunning
    parked.close()

  test "an exited process that is not yet reaped is not running":
    let parked = start(@[ParkFlag])
    let found = ownedProcess(parked.processID)
    ck signalPid(parked.processID, SIGKILL)
    # Not reaped yet: the PID still names a zombie of this process.
    ck waitUntil(proc (): bool = processStartTime(parked.processID) == "")
    ck not found.isRunning
    ck not found.signalOwned(SIGTERM)
    discard parked.waitForExit()
    parked.close()

  test "signalPid refuses PID 1, non-positive PIDs and this process":
    ck not signalPid(1, 0)
    ck not signalPid(0, 0)
    ck not signalPid(-1, 0)
    ck not signalPid(getCurrentProcessId(), 0)
    ck not ownedProcess(getCurrentProcessId()).signalOwned(0)
    ck childPids(0).len == 0
    ck childPids(-5).len == 0

removeDir(scratch)

whenEveryTestRan "the assertion count is what this file says it is":
  check countedAssertions == 28
  echo "CHECKS: " & $countedAssertions
