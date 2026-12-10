## owned_processes_test.nim — the primitives that end only the processes this
## program started (`src/common/owned_processes.nim`).
##
## Every case starts the processes it stops AND a decoy that a name or a
## command-line pattern would have matched too, and asserts that the decoy is
## untouched: `killall` and `pkill -f` lack that property, and each primitive
## exists to have it. The decoys run `sleep 600` exactly like the processes
## that are stopped, so `pkill -f 'sleep 600'` would end them all.
##
## POSIX only: the module is empty on Windows. Run with:
##   nim c -r --hints:off --warnings:off src/common/owned_processes_test.nim

import std/[os, osproc, posix, sequtils, tempfiles, times, unittest]
import assertion_tally
import owned_processes

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads exactly this
# spelling as the file's assertion count.
const ExpectedAssertions = 37

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

let bashExe = findExe("bash")
let sleepExe = findExe("sleep")
if bashExe.len == 0 or sleepExe.len == 0:
  quit("owned_processes_test: `bash` and `sleep` must be on PATH", 2)

proc waitUntil(timeoutMs: int; condition: proc (): bool): bool =
  let deadline = epochTime() + timeoutMs.float / 1000
  while not condition():
    if epochTime() >= deadline:
      return false
    sleep(20)
  true

proc settledDescendants(pid, count: int): seq[int] =
  ## The descendants of `pid` once there are `count` of them, or what there
  ## is after five seconds (the case's own length check then fails).
  discard waitUntil(5000, proc (): bool = descendantsOf(pid).len >= count)
  descendantsOf(pid)

proc discardTree(p: Process) =
  ## End a process this test started, and its descendants, by PID.
  for pid in descendantsOf(p.processID):
    discard posix.kill(Pid(pid), SIGKILL)
  if p.running:
    p.kill()
  discard p.waitForExit()
  p.close()

suite "owned processes":

  test "descendantsOf lists a held process's children and grandchildren, not a sibling":
    # `held` becomes `sleep 603`; its child becomes `sleep 602`, whose child
    # is `sleep 601`. `decoy` is a second child of this test, so it is the
    # held process's sibling, with the held process's own command line.
    let held = startProcess(bashExe, args = @["-c",
      "bash -c 'sleep 601 & exec sleep 602' & exec sleep 603"])
    let decoy = startProcess(sleepExe, args = @["603"])
    let below = settledDescendants(held.processID, 2)
    ck below.len == 2
    ck held.processID notin below
    ck decoy.processID notin below
    # Parents come before their children.
    let table = processTable()
    var parentOfSecond = 0
    for entry in table:
      if below.len == 2 and entry.pid == below[1]:
        parentOfSecond = entry.ppid
    ck below.len == 2 and parentOfSecond == below[0]
    discardTree(held)
    discardTree(decoy)

  test "stopGroup ends every process of the group, not the same command line outside it":
    let script = "sleep 600 & sleep 600 & wait"
    let group = startProcess(bashExe, args = @["-c", script],
                             options = {poDaemon})
    let decoy = startProcess(bashExe, args = @["-c", script])
    # The isolation is asserted, not assumed: a group signal reaches the
    # right processes only because `poDaemon` gave `group` a group of its
    # own, and the decoy shares this test's group.
    ck leadsOwnGroup(group.processID)
    ck not leadsOwnGroup(decoy.processID)
    let members = @[group.processID] & settledDescendants(group.processID, 2)
    let decoys = @[decoy.processID] & settledDescendants(decoy.processID, 2)
    ck members.len == 3
    ck decoys.len == 3
    ck stopGroup(group)
    ck members.allIt(not isRunning(it))
    ck decoys.allIt(isRunning(it))
    group.close()
    discardTree(decoy)

  test "signalGroup refuses group 1 and below and the caller's own group":
    # Signal 0 delivers nothing, so a refusal that failed would show here
    # without harming anything.
    ck not signalGroup(1, 0)
    ck not signalGroup(0, 0)
    ck not signalGroup(-1, 0)
    ck not signalGroup(int(getpgrp()), 0)

  test "stopGroup refuses a child that does not lead its own group":
    # Started without `poDaemon`, so it is in this test's group: ending
    # "its group" would end this test and whatever started it.
    let child = startProcess(sleepExe, args = @["600"])
    ck not leadsOwnGroup(child.processID)
    ck not stopGroup(child)
    ck child.running
    discardTree(child)

  test "stopRecordedGroup ends the group of the shell that recorded its PID, not the same shell outside it":
    let dir = createTempDir("owned-processes-test-", "")
    defer: removeDir(dir)
    let pidFile = dir / "window.pid"
    let decoyPidFile = dir / "decoy.pid"
    # The window's shell, as a terminal emulator runs it: it records `$$`
    # in the file it is given, starts a `sleep`, and becomes `sleep` itself.
    let window = "echo $$ > \"$0\"; sleep 600 & exec sleep 600"
    # The emulator stand-in starts that shell as a job of its own (`set -m`
    # gives a job its own process group, as an emulator gives the shell it
    # runs), waits for it, and then stays alive. It is not in the window's
    # group, so it must survive.
    let emulator = startProcess(bashExe, args = @["-c",
      "set -m; \"$0\" -c \"$1\" \"$2\" & wait; exec sleep 600",
      bashExe, window, pidFile])
    # The same shell run directly by this test, in this test's group.
    let decoy = startProcess(bashExe, args = @["-c", window, decoyPidFile])
    ck waitUntil(5000, proc (): bool =
      readPidFile(pidFile) > 0 and readPidFile(decoyPidFile) > 0)
    let shell = readPidFile(pidFile)
    ck leadsOwnGroup(shell)
    let windowProcesses = @[shell] & settledDescendants(shell, 1)
    let decoys = @[decoy.processID] & settledDescendants(decoy.processID, 1)
    ck windowProcesses.len == 2
    ck stopRecordedGroup(pidFile)
    ck windowProcesses.allIt(not isRunning(it))
    ck decoys.allIt(isRunning(it))
    ck emulator.running
    discardTree(decoy)
    discardTree(emulator)

  test "stopRecordedGroup is a no-op for a missing or garbled PID file":
    let dir = createTempDir("owned-processes-test-", "")
    defer: removeDir(dir)
    ck stopRecordedGroup(dir / "never-written.pid")
    writeFile(dir / "garbled.pid", "1\n")
    ck readPidFile(dir / "garbled.pid") == 0
    ck stopRecordedGroup(dir / "garbled.pid")

  test "stopTree ends a held child and the processes below it, not the same command line beside them":
    # Both stay in this test's group: `stopTree` needs no group of its own,
    # and must not signal the group it is in.
    let script = "sleep 600 & sleep 600 & wait"
    let held = startProcess(bashExe, args = @["-c", script])
    let decoy = startProcess(bashExe, args = @["-c", script])
    let below = settledDescendants(held.processID, 2)
    let decoys = @[decoy.processID] & settledDescendants(decoy.processID, 2)
    ck below.len == 2
    ck decoys.len == 3
    ck stopTree(held)
    ck not held.running
    ck below.allIt(not isRunning(it))
    ck decoys.allIt(isRunning(it))
    held.close()
    discardTree(decoy)

  test "stopTree kills what ignores SIGTERM once the grace period is over":
    # `trap '' TERM` is inherited: the shell and its `sleep` both ignore it.
    let held = startProcess(bashExe, args = @["-c",
      "trap '' TERM; sleep 600 & wait"])
    let below = settledDescendants(held.processID, 1)
    ck below.len == 1
    ck stopTree(held, graceMs = 300)
    ck not held.running and below.allIt(not isRunning(it))
    held.close()

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
