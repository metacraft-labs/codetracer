## cleanup_test.nim — `stopCoreProcess` interrupts the dispatcher of the
## recording it is given, and no other process with the dispatcher's name.
##
## When `ct` records the core (`recordCore`), the process it holds is the
## recorder, and the dispatcher (`replay-server`) runs below it. Stopping that
## recording means interrupting the dispatcher (SIGINT) and leaving the
## recorder alone, so that the recorder can finish the recording. The
## dispatcher used to be found by its name (`killall -SIGINT replay-server`),
## which interrupted every `replay-server` of the same user as well: another
## CodeTracer instance's, another checkout's, another test run's.
##
## The test holds a stand-in recorder (a shell whose foreground child is a
## `replay-server`) and starts a second `replay-server` beside it: a decoy
## that a name matches just as well. Both run one small program that only
## waits, compiled here into a file named `replay-server`, so the kernel's name
## for each process (the name `killall` compares) is the dispatcher's.
##
## POSIX only: the stop is a signal. Run it as its lane does:
##   bash ci/lib/run-nim-test-lane.sh ct-cli-units --file src/ct/launch/cleanup_test.nim

import std/[os, osproc, strutils, tempfiles, times, unittest]
import ../../common/assertion_tally
import cleanup

when defined(posix):
  import std/posix
  import ../../common/owned_processes

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads exactly this
# spelling as the file's assertion count.
const ExpectedAssertions = 3

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const DispatcherName = "replay-server"

# The `nim` on PATH (the dev shell's is a wrapper that tells the compiler
# where its standard library is), else the compiler that built this test.
let nimExe =
  if findExe("nim").len > 0: findExe("nim") else: getCurrentCompilerExe()

when defined(posix):
  proc waitUntil(timeoutMs: int; condition: proc (): bool): bool =
    let deadline = epochTime() + timeoutMs.float / 1000
    while not condition():
      if epochTime() >= deadline:
        return false
      sleep(20)
    true

  proc buildDispatcherStandIn(dir: string): string =
    ## A program that only waits, with every signal at its default action,
    ## in a file named like the dispatcher. A copy of `sleep` would not do:
    ## a multi-call coreutils (nixpkgs builds one) renames the process after
    ## the tool it runs.
    let source = dir / "dispatcher_stand_in.nim"
    writeFile(source, "import std/os\nsleep(600_000)\n")
    result = dir / DispatcherName
    let (output, code) = execCmdEx(quoteShellCommand([nimExe, "c",
      "--hints:off", "--warnings:off", "--skipParentCfg",
      "--nimcache:" & (dir / "nimcache"), "-o:" & result, source]))
    if code != 0:
      raise newException(OSError,
        "could not compile the dispatcher stand-in:\n" & output)

  proc dispatcherBelow(held: int): int =
    ## The PID of a running `replay-server` below `held`, or 0.
    let table = processTable()
    let below = descendantsOf(held, table)
    for entry in table:
      if entry.pid in below and not entry.zombie and
          nameMatches(entry.name, DispatcherName):
        return entry.pid
    0

  proc ignoresSigint(pid: int): bool =
    ## Linux: whether SIGINT is in the process's ignored set (`SigIgn:` in
    ## `/proc/<pid>/status`, a hexadecimal mask with bit `signal - 1`).
    for line in lines("/proc" / $pid / "status"):
      if line.startsWith("SigIgn:"):
        let mask = fromHex[uint64](line["SigIgn:".len .. ^1].strip)
        return (mask and (1'u64 shl (SIGINT - 1))) != 0
    false

  proc discardTree(p: Process) =
    ## End a process this test started, and its descendants, by PID.
    for pid in descendantsOf(p.processID):
      discard posix.kill(Pid(pid), SIGKILL)
    if p.running:
      p.kill()
    discard p.waitForExit()
    p.close()

  suite "stopCoreProcess":

    test "the recording's dispatcher is interrupted, another replay-server is not":
      let bashExe = findExe("bash")
      require bashExe.len > 0
      let dir = createTempDir("ct-cleanup-test-", "")
      defer: removeDir(dir)
      let dispatcherExe = buildDispatcherStandIn(dir)
      let ended = dir / "dispatcher-ended"
      # Another CodeTracer instance's dispatcher: the same program, the same
      # name, and not below the recording this test holds.
      let decoy = startProcess(dispatcherExe)
      defer: discardTree(decoy)
      # The recording: a stand-in recorder whose foreground child is the
      # dispatcher. When the dispatcher ends, the recorder notes it and goes
      # on running, as a recorder finishes its recording.
      let held = startProcess(bashExe, args = @["-c",
        "\"$1\"; echo ended > \"$2\"; exec sleep 600",
        "recorder", dispatcherExe, ended])
      defer: discardTree(held)
      discard waitUntil(5000, proc (): bool =
        dispatcherBelow(held.processID) != 0)
      let dispatcher = dispatcherBelow(held.processID)
      require dispatcher != 0
      when defined(linux):
        # SIGINT has to reach both with its default action, or what follows
        # would not show which of them was signalled.
        require not ignoresSigint(dispatcher)
        require not ignoresSigint(decoy.processID)

      stopCoreProcess(held, recordCore = true)

      ck waitUntil(5000, proc (): bool = fileExists(ended))
      # The decoy gets as long as a signal takes to end a process; it must
      # still be running after that.
      discard waitUntil(1000, proc (): bool = not decoy.running)
      ck decoy.running
      # The recorder is left to finish the recording.
      ck held.running

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $countedAssertions
  when defined(posix):
    check countedAssertions == ExpectedAssertions
  else:
    check countedAssertions == 0
