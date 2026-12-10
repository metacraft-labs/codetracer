## Unit tests for ``recorder_version_probe``: the ``<recorder> --version``
## probe ``ct record`` runs, on its failure path only, to REPORT the version
## of a recorder that wrote a trace format version this ``ct`` refuses
## (GitHub #909, ``CLI/ct/record.md`` §"Corner Cases", "Recorder present but
## wrong version").
##
## The probe may never change the outcome and may never hold it up: the
## refusal is printed after it returns.  So these cases pin three things
## about it, each through a real child process (a ``/bin/sh`` script, the
## shape most recorder wrappers have):
##
## * the cap is a real bound on WALL time, including when the direct child
##   is a wrapper whose own child holds the output pipe -- and that child
##   does not outlive the probe;
## * a ``--version`` that exits non-zero is "no version", whatever it
##   printed (an error text is not a version);
## * a version line is the first non-empty line, stripped.
##
## Mocking justification (workspace policy on mock objects): none.  The
## scripts are real executables the probe really runs.
##
## Compile and run:
##   nim c -r src/ct/trace/recorder_version_probe_test.nim

when not defined(posix):
  {.fatal: "recorder_version_probe_test drives /bin/sh scripts: POSIX only".}

import std/[os, posix, strutils, times, unittest]
import recorder_version_probe

proc scratchDir(name: string): string =
  result = getTempDir() / "ct-recorder-version-probe-test" / name
  removeDir(result)
  createDir(result)

proc writeScript(dir, name, body: string): string =
  ## An executable ``/bin/sh`` script ``dir/name`` with ``body``.
  result = dir / name
  writeFile(result, "#!/bin/sh\n" & body)
  setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec})

proc alive(pid: Pid): bool =
  ## ``kill(pid, 0)`` succeeds while ``pid`` exists (a zombie included).
  posix.kill(pid, 0) == 0

suite "recorder --version probe":

  test "a recorder that answers is reported by its first non-empty line":
    # The control for every "no version" case below: the same probe, a
    # script that answers, a version comes back.
    let dir = scratchDir("answers")
    let exe = writeScript(dir, "recorder",
      "echo\necho '  tool version = 1.2.3  '\necho second line\n")
    check recorderVersionLine(exe) == "tool version = 1.2.3"

  test "a --version that outlives the cap returns within the cap, and its wrapper's child does not survive (#909 review)":
    # The review's case: the direct child is a `/bin/sh` wrapper and the
    # process that holds the output pipe is ITS child.  Killing only the
    # direct child and then reading the pipe to EOF waits for the
    # grandchild: here 30 s, against a 2 s cap.  The grandchild's own
    # 30 s is the watchdog -- a probe that waits for it still returns, and
    # this case then fails by name on the elapsed time instead of wedging.
    #
    # `sleep` is resolved from PATH, not named as `/bin/sleep`: NixOS has
    # no `/bin/sleep`, so the background job failed to start, `wait`
    # returned at once and the wrapper printed "late" in 0.00 s (CI run
    # 47040486993, a NixOS runner) -- a red that said nothing about the
    # probe.  The cap leaves a loaded host time to fork the grandchild and
    # write its pid before the probe fires; at 2 s it is still far below
    # the grandchild's 30 s, so both claims below keep their force.
    # Unresolved: a coreutils built as one multi-call binary links `sleep`
    # to `coreutils`, which, run by that name, takes "30" for a program
    # name and exits 1 at once -- the same 0.00 s "late" as a missing sleep.
    let sleepExe = findExe("sleep", followSymlinks = false)
    require sleepExe.len > 0
    let dir = scratchDir("hangs")
    let pidFile = dir / "grandchild.pid"
    let exe = writeScript(dir, "recorder",
      quoteShell(sleepExe) & " 30 &\n" &
      "echo $! > " & quoteShell(pidFile) & "\n" &
      "wait\n" &
      "echo late\n")
    const capMs = 2_000
    let started = epochTime()
    let line = recorderVersionLine(exe, timeoutMs = capMs)
    let elapsed = epochTime() - started
    checkpoint("probe returned " & line.escape & " after " &
               formatFloat(elapsed, ffDecimal, 2) & " s")
    check line == ""
    # The cap, plus the probe's grace between SIGTERM and SIGKILL, plus
    # slack for a loaded host: far below the grandchild's 30 s.
    check elapsed < capMs / 1000 + 4.0

    # And the grandchild was taken down with its wrapper rather than left
    # running with the pipe.  It is reparented and reaped once killed, so
    # give that a moment before calling it a survivor.
    require fileExists(pidFile)
    let grandchild = Pid(parseInt(readFile(pidFile).strip()))
    let deadline = epochTime() + 3.0
    while alive(grandchild) and epochTime() < deadline:
      sleep(50)
    let survived = alive(grandchild)
    if survived:
      discard posix.kill(grandchild, SIGKILL)   # do not leave it behind
    check not survived

  test "a --version that exits non-zero is reported as no version (#909 review)":
    # An error text is not a version: "reports: error: unknown option"
    # would put the recorder's complaint where its version belongs.
    let dir = scratchDir("fails")
    let exe = writeScript(dir, "recorder",
      "echo 'error: unrecognized option --version' >&2\nexit 2\n")
    check recorderVersionLine(exe) == ""

  test "a file that is not executable is not run":
    let dir = scratchDir("not-executable")
    let path = dir / "recorder"
    writeFile(path, "#!/bin/sh\necho should-not-run\n")
    setFilePermissions(path, {fpUserRead, fpUserWrite})
    check recorderVersionLine(path) == ""
    check recorderVersionLine(dir / "absent") == ""
    check recorderVersionLine("") == ""

suite "runBounded: what a time-limited run did":
  # `ct doctor` reports WHY a program did not answer, so the runner keeps
  # "could not be run", "did not finish in time" and "exited with a status"
  # apart.  `recorderVersionLine` above is built on it and folds them into "".

  test "a program that runs reports its status and everything it printed":
    let dir = scratchDir("bounded-status")
    let exe = writeScript(dir, "tool",
      "echo to-stdout\necho to-stderr >&2\nexit 3\n")
    let run = runBounded([exe, "--version"], 5_000)
    check run.started
    check not run.timedOut
    check run.exited
    check run.exitCode == 3
    check "to-stdout" in run.output
    check "to-stderr" in run.output
    check run.error == ""

  test "a file that is missing or not executable is not started, and says which":
    let dir = scratchDir("bounded-not-started")
    let path = dir / "tool"
    writeFile(path, "#!/bin/sh\necho should-not-run\n")
    setFilePermissions(path, {fpUserRead, fpUserWrite})
    let notExecutable = runBounded([path], 5_000)
    check not notExecutable.started
    check "not executable" in notExecutable.error
    let absent = runBounded([dir / "absent"], 5_000)
    check not absent.started
    check "does not exist" in absent.error
    let empty = runBounded(newSeq[string](), 5_000)
    check not empty.started

  test "a program exec refuses is not started (not an exit status 127 it chose)":
    # The interpreter line names a file that does not exist, so `execve`
    # fails in the child after the fork; the runner reports that as a
    # program that could not be run.
    let dir = scratchDir("bounded-exec-refused")
    let exe = dir / "tool"
    writeFile(exe, "#!" & (dir / "no-such-interpreter") & "\necho never\n")
    setFilePermissions(exe, {fpUserRead, fpUserWrite, fpUserExec})
    let run = runBounded([exe], 5_000)
    check not run.started
    check run.error.len > 0
    # A program that RUNS and exits 127 is a status, not a refusal.
    let chooses127 = writeScript(dir, "exits-127", "exit 127\n")
    let ran = runBounded([chooses127], 5_000)
    check ran.started
    check ran.exited
    check ran.exitCode == 127

  test "a program that outlives the limit is stopped and reported as timed out":
    let sleepExe = findExe("sleep", followSymlinks = false)
    require sleepExe.len > 0
    let dir = scratchDir("bounded-timeout")
    let exe = writeScript(dir, "tool", "exec " & quoteShell(sleepExe) & " 30\n")
    let started = epochTime()
    let run = runBounded([exe], 500)
    let elapsed = epochTime() - started
    checkpoint("returned after " & formatFloat(elapsed, ffDecimal, 2) & " s")
    check run.started
    check run.timedOut
    check not run.exited
    check elapsed < 0.5 + 4.0
