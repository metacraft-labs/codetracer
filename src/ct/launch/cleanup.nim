import
  std/[os, osproc],
  ../globals

when not defined(windows):
  import std/posix
  import ../../common/owned_processes

const
  DispatcherProcessName* = "replay-server"
    ## The kernel's name for the dispatcher process (`/proc/<pid>/comm`).
    ## Used only to tell the dispatcher apart from the other processes UNDER
    ## the recorder this launcher started — never to look for processes on
    ## the host.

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

when not defined(windows):
  proc stopProcess*(pid: int; sig: cint = SIGINT): bool =
    ## Send `sig` to `pid`: a process this launcher started, or found under one
    ## it started, and holds the PID of. True when the signal was delivered.
    ##
    ## This used to take a NAME and run `killall`, which signals every
    ## process of that name the user owns: other CodeTracer instances'
    ## dispatchers included. A PID can only name the launcher's own process.
    signalPid(pid, sig)

  proc dispatchersUnder*(recorderPid: int): seq[int] =
    ## The dispatcher processes running under the recorder `recorderPid`:
    ## the topmost `DispatcherProcessName` process on each branch of the
    ## recorder's own process tree. A dispatcher's own `replay-server`
    ## workers are its business and are not listed; a process outside the
    ## recorder's tree is never looked at.
    var frontier = @[recorderPid]
    while frontier.len > 0:
      let parent = frontier.pop()
      for child in childPids(parent):
        if processName(child) == DispatcherProcessName:
          result.add child
        else:
          frontier.add child

proc stopCoreProcess*(process: Process, recordCore: bool) =
  if not recordCore:
    discard
    echo "stop core process"
    # send SIGTERM so we can cleanup and stop task processes from core
    process.stop()

    echo "[codetracer PID]: ", getCurrentProcessId()
  else:
    # rr is `process`, but we want to stop only
    # the core process, not rr itself
    # so rr can finish the recording
    # of our core process correctly.
    #
    # The dispatcher is found in rr's own process tree, so another
    # CodeTracer instance's dispatcher on the same host is never signalled.
    #
    # TODO: adapt for rr/gdb backend? here assuming replay-server
    echo ""
    when defined(windows):
      echo "stopping dispatcher: not supported on Windows"
    else:
      let dispatchers = dispatchersUnder(process.processID)
      if dispatchers.len == 0:
        echo "stopping dispatcher: no " & DispatcherProcessName &
          " is running under the recorder (pid " & $process.processID &
          "); nothing to stop"
        return
      echo "stopping dispatcher:"
      for pid in dispatchers:
        discard stopProcess(pid, SIGINT)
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
