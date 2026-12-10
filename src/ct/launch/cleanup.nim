import
  std/[os, osproc],
  ../globals

when not defined(windows):
  import std/[posix, sets]
  import ../../common/owned_processes

var onInterrupt: proc: void
proc cleanup*: void {.noconv.} =
  echo "codetracer: cleanup!"
  if not onInterrupt.isNil:
    onInterrupt()
  # important: signal handlers should be
  # signal-safe https://man7.org/linux/man-pages/man7/signal-safety.7.html

  # Franz found an issue
  # https://gitlab.com/metacraft-labs/code-tracer/CodeTracer/-/merge_requests/116#note_1360620095
  # which shows maybe we need to stop the electron process if not stopped too
  if electronPid != -1:
    when defined(windows):
      discard
    else:
      discard kill(electronPid.Pid, SIGKILL)

proc stop*(process: Process) =
  process.terminate()

const DispatcherProcessName* = "replay-server"
  ## The kernel's name for the dispatcher's process (its executable's file
  ## name).

when not defined(windows):
  proc stopProcess*(root: Process; processName: string;
                    signal: cint = SIGINT): seq[int] =
    ## Send `signal` to the processes named `processName` among `root` and
    ## its descendants, and return their PIDs.
    ##
    ## Only the tree of a process this program holds is searched. Another
    ## process of the same name (another CodeTracer instance's dispatcher,
    ## another checkout's, a test run's) is not below `root` and is never
    ## signalled, which is what selecting by name alone (`killall <name>`)
    ## cannot promise. A process that left the tree (a daemon) is not
    ## signalled either.
    let table = processTable()
    var inTree = toHashSet(descendantsOf(root.processID, table))
    inTree.incl root.processID
    for entry in table:
      if entry.pid in inTree and not entry.zombie and
          nameMatches(entry.name, processName) and
          posix.kill(Pid(entry.pid), signal) == 0:
        result.add entry.pid

proc stopCoreProcess*(process: Process, recordCore: bool) =
  if not recordCore:
    echo "stop core process"
    # send SIGTERM so we can cleanup and stop task processes from core
    process.stop()

    echo "[codetracer PID]: ", getCurrentProcessId()
  else:
    # `process` is the recorder (rr, probably), and the dispatcher runs below
    # it. Interrupt only the dispatcher, so that the recorder can finish
    # recording it, and only this recording's dispatcher: the dispatchers of
    # other CodeTracer instances have the same name.
    #
    # TODO: adapt for rr/gdb backend? here assuming replay-server
    echo ""
    echo "stopping dispatcher:"
    when defined(windows):
      # Recording the core runs under rr, which is Linux-only.
      echo "(recording the core is not supported on Windows)"
    else:
      if stopProcess(process, DispatcherProcessName, SIGINT).len == 0:
        echo "no ", DispatcherProcessName, " is running below the recorder (PID ",
          process.processID, ")"
    echo ""
    echo "stopping dispatcher: might show an exception.."
    echo "(if it's not from dispatcher, then probably it's a codetracer bug)"
    echo "WAIT FOR \"record ready\" message"
    echo ""

when not defined(windows):
  onSignal(SIGINT):
    cleanup()
    quit(1)

  onSignal(SIGTERM):
    cleanup()
    quit(0)
