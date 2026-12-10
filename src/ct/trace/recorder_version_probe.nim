## ``<recorder> --version``, asked by ``ct record`` on ONE path only: the
## recorder exited 0 but wrote a trace format version this ``ct`` refuses
## (GitHub #909; ``CLI/ct/record.md`` §"Corner Cases", "Recorder present but
## wrong version": "Report both versions").  The answer is quoted in
## ``recorder_dispatch.staleRecorderMessage``; it never changes the outcome,
## and it may not delay it either, because the refusal is printed after the
## probe returns.
##
## ``runBounded`` is the time-limited runner underneath it, kept separate so
## a caller that must say WHY a program did not answer can tell "could not be
## started" from "did not finish in time" from "exited with a status":
## ``ct doctor`` (``src/ct/doctor.nim``) runs every readiness probe through it
## with its own 10-second limit.
##
## Why ``runquota_process`` and not ``std/osproc``.  The first version used
## ``startProcess`` + ``waitForExit(timeout)`` + ``outputStream.readAll()``.
## That cap was not a bound: on a timeout ``waitForExit`` kills the DIRECT
## child only (and reports its signal status, so a ``-1`` "still running"
## arm never ran), and ``readAll`` then reads the pipe to EOF -- which comes
## only when every process holding the write end has exited.  A recorder
## that is a ``#!/bin/sh`` wrapper, the usual shape, has its real work in a
## grandchild that holds that pipe, so ``sleep 20; echo late`` held the
## refusal for 20 s against a 5 s cap.  ``runquota_process`` starts the
## child in its own process group, polls the pipes against a deadline, and
## on a timeout signals the whole GROUP (SIGTERM, then SIGKILL after 1 s;
## a Job Object on Windows), draining only what is already there.  It is
## the runner ``ct test``'s providers already use (``ct_test/process_exec``).

import std/[ os, strutils ]
import runquota_process

type
  BoundedRun* = object
    ## What one time-limited run of a command did (``runBounded``).  The
    ## outcomes are kept apart because their meanings differ for a caller
    ## that has to say WHY a program did not answer (``ct doctor``'s
    ## ``reason``): could not be started, did not finish in time, finished
    ## with a status, or was killed by a signal.
    started*: bool
      ## The program was executed.  false when it is not an executable file
      ## or ``exec`` refused it; ``error`` then says why.
    timedOut*: bool
      ## It did not finish within the limit and was killed with its process
      ## group.
    exited*: bool
      ## It exited on its own; ``exitCode`` is its status.  false when it was
      ## killed by a signal (or timed out).
    exitCode*: int
    output*: string
      ## What it printed: stdout, then stderr (POSIX launches already merge
      ## stderr into stdout; a backend that keeps them apart has both here).
    error*: string
      ## Why it could not be started; "" when ``started``.

const
  RecorderVersionProbeTimeoutMs* = 5_000
    ## How long ``--version`` gets.  The probe returns within this plus the
    ## runner's 1 s SIGTERM-to-SIGKILL grace, whatever the recorder's
    ## children do.
  RecorderVersionCaptureLimit = 64 * 1024
    ## A version is one line; the bound only keeps a chatty recorder from
    ## filling memory.
  ExecFailureMarker = "runquota: cannot execute "
    ## The line ``runquota_process``'s child writes before ``_exit(127)``
    ## when ``execve`` refuses the program: the launch itself succeeds (the
    ## fork did), so this is how a refused ``exec`` is told from a program
    ## that ran and chose to exit 127.

proc firstNonEmptyLine*(text: string): string =
  ## The first line of ``text`` with something on it, stripped; "" if none.
  for line in text.splitLines():
    if line.strip().len > 0:
      return line.strip()
  ""

proc runBounded*(argv: openArray[string], timeoutMs: int,
                 captureLimit = RecorderVersionCaptureLimit): BoundedRun =
  ## Run ``argv`` (``argv[0]`` an absolute path or a name looked up on
  ## ``PATH``) in its own process group with no input, capture what it
  ## prints, and stop the whole group if it has not finished after
  ## ``timeoutMs``.  Returns within ``timeoutMs`` plus the runner's 1 s
  ## SIGTERM-to-SIGKILL grace whatever the program's children do.  Never
  ## raises.
  if argv.len == 0 or argv[0].len == 0:
    result.error = "no program to run"
    return
  let exe = argv[0]
  if exe.contains({'/', '\\'}):
    # A path: say precisely what is wrong with it rather than leaving the
    # child to fail its `exec`.
    try:
      if not fileExists(exe):
        result.error = exe & " does not exist"
        return
      if fpUserExec notin getFilePermissions(exe):
        result.error = exe & " is not executable"
        return
    except CatchableError as e:
      result.error = exe & ": " & e.msg
      return
  try:
    var child = launchProcess(commandSpec(
      argv = argv,
      stdoutLimit = captureLimit,
      stderrLimit = captureLimit,
      createProcessGroup = true))
    defer: child.close()
    let done = waitForCompletion(child, timeoutMs)
    result.output = done.stdout
    if done.stderr.len > 0:
      if result.output.len > 0:
        result.output.add("\n")
      result.output.add(done.stderr)
    if done.exited and done.exitCode == 127 and
       result.output.strip().startsWith(ExecFailureMarker):
      result.error = firstNonEmptyLine(result.output)
      return
    result.started = true
    result.timedOut = done.timedOut
    result.exited = done.exited and not done.timedOut
    result.exitCode = done.exitCode
  except CatchableError as e:
    result.started = false
    result.error = "could not start " & exe & ": " & e.msg

proc recorderVersionLine*(exe: string,
                          timeoutMs = RecorderVersionProbeTimeoutMs): string =
  ## The first non-empty line, stripped, that ``<exe> --version`` prints
  ## when it exits 0 within ``timeoutMs``; "" otherwise -- when ``exe`` is
  ## not an executable file, cannot be started, does not answer in time
  ## (it is killed with its process group), is killed by a signal, or exits
  ## non-zero (what a failing ``--version`` prints is an error, not a
  ## version), or prints nothing.  Never raises.
  if exe.len == 0 or not fileExists(exe):
    return ""
  let run = runBounded([exe, "--version"], timeoutMs)
  if not run.started or run.timedOut or not run.exited or run.exitCode != 0:
    return ""
  firstNonEmptyLine(run.output)
