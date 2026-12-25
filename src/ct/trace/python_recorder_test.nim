## Unit tests for ``python_recorder``: which command records a Python program,
## and what the user is told when there is none.
##
## Every case runs the production resolver against a real environment (the
## variables and ``PATH`` of this process) and real executables.
##
## Mocking justification (workspace policy on mock objects): the interpreters
## and recorders are ``/bin/sh`` stand-ins.  The question under test is which
## of several installed programs is CHOSEN, which needs programs that differ
## only in where they are and what they answer; two real Pythons with
## different recorders would test the same choice and need a build of the
## recorder per case.  ``ci/test/python-recorder-smoke.sh`` records through a
## real interpreter and the real recorder.  The import check itself is also run
## here by a real ``python3`` when the host has one.
##
## Compile and run:
##   nim c -r src/ct/trace/python_recorder_test.nim

when not defined(posix):
  {.fatal: "python_recorder_test drives /bin/sh scripts: POSIX only".}

import std/[os, strutils, unittest]
import python_recorder, recorder_dispatch

let hostPython = findExe("python3")
  ## Looked up before any case replaces ``PATH``.

proc writeScript(path, body: string) =
  createDir(path.parentDir)
  writeFile(path, "#!/bin/sh\n" & body)
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})

proc writeInterpreter(path, status: string) =
  ## Stands in for a Python that answers the import check with ``status``.
  writeScript(path, "echo 'site customisation noise'\necho '" &
    PythonRecorderCheckPrefix & "{\"status\": \"" & status &
    "\", \"error\": \"ImportError(1)\"}'\n")

suite "which command records a Python program":

  let root = getTempDir() / "ct-python-recorder-test"
  let binDir = root / "bin"          # the whole of PATH in every case
  let good = root / "good" / "python"
  let bare = root / "bare" / "python"
  let broken = root / "broken" / "python"
  let standalone = root / "standalone" / PythonRecorderCommandName
  let onPath = binDir / PythonRecorderCommandName
  let viaGood = RecorderCommand(exe: good, args: @["-m", PythonRecorderModule])

  var savedPath = ""
  var saved: seq[(string, bool, string)]

  setup:
    removeDir(root)
    createDir(binDir)
    writeInterpreter(good, "ok")
    writeInterpreter(bare, "missing")
    writeInterpreter(broken, "error")
    writeScript(standalone, "exit 0\n")
    savedPath = getEnv("PATH")
    putEnv("PATH", binDir)
    saved = @[]
    for name in @[PythonRecorderEnvVar] & @PythonInterpreterEnvVars:
      saved.add((name, existsEnv(name), getEnv(name)))
      delEnv(name)

  teardown:
    putEnv("PATH", savedPath)
    for (name, present, value) in saved:
      if present: putEnv(name, value) else: delEnv(name)
    removeDir(root)

  test "a named interpreter that has the module runs it, with nothing on PATH":
    putEnv("CODETRACER_PYTHON_INTERPRETER", good)
    let recorder = resolvePythonRecorder()
    check recorder.found
    check recorder.command == viaGood
    check recorder.interpreter == good
    check recorder.errorLines.len == 0

  test "the interpreter passed to db-backend-record is used, before the variables":
    putEnv("CODETRACER_PYTHON_INTERPRETER", bare)
    check resolvePythonRecorder(good).command == viaGood

  test "the override alone is enough: no interpreter is needed":
    putEnv(PythonRecorderEnvVar, standalone)
    let recorder = resolvePythonRecorder()
    check recorder.command == RecorderCommand(exe: standalone)
    check recorder.interpreter == ""

  test "the override wins over an interpreter that has the module, and over PATH":
    writeScript(onPath, "exit 0\n")
    putEnv(PythonRecorderEnvVar, standalone)
    putEnv("CODETRACER_PYTHON_INTERPRETER", good)
    check resolvePythonRecorder().command.exe == standalone
    check resolvePythonRecorder(good).command.exe == standalone

  test "a wrong override is an error that names it, whatever else would work":
    writeScript(onPath, "exit 0\n")
    putEnv("CODETRACER_PYTHON_INTERPRETER", good)
    let plainFile = root / "trace.py"
    writeFile(plainFile, "pass\n")
    for (value, reason) in [(root / "absent", "there is no such file"),
                            (plainFile, "that file is not executable")]:
      checkpoint("override: " & value)
      putEnv(PythonRecorderEnvVar, value)
      let recorder = resolvePythonRecorder()
      check not recorder.found
      let text = recorder.errorLines.join("\n")
      checkpoint(text)
      check text.startsWith("error: " & PythonRecorderEnvVar & " is set to")
      check value in text
      check reason in text
    # The control: with the variable gone the same environment records.
    delEnv(PythonRecorderEnvVar)
    check resolvePythonRecorder().command == viaGood

  test "a directory as the override is reported, and the search goes on":
    # The variable also names the recorder's repository, for test and CI tooling.
    putEnv(PythonRecorderEnvVar, root)
    putEnv("CODETRACER_PYTHON_INTERPRETER", good)
    let viaInterpreter = resolvePythonRecorder()
    check viaInterpreter.command == viaGood
    check viaInterpreter.note == "note: " & PythonRecorderEnvVar &
      " names a directory, not a recorder executable; using the interpreter instead"
    delEnv("CODETRACER_PYTHON_INTERPRETER")
    writeScript(onPath, "exit 0\n")
    let viaPath = resolvePythonRecorder()
    check viaPath.command == RecorderCommand(exe: onPath)
    check "names a directory" in viaPath.note
    check "using the interpreter" notin viaPath.note
    # The control: no directory, no note.
    delEnv(PythonRecorderEnvVar)
    check resolvePythonRecorder().note == ""

  test "a directory as the override is in the error when nothing else resolves":
    putEnv(PythonRecorderEnvVar, root)
    for interpreter in ["", bare]:
      checkpoint("interpreter: " & interpreter)
      putEnv("CODETRACER_PYTHON_INTERPRETER", interpreter)
      let recorder = resolvePythonRecorder()
      check not recorder.found
      check recorder.note == ""
      let text = recorder.errorLines.join("\n")
      checkpoint(text)
      check text.startsWith("error:")
      check (PythonRecorderEnvVar & " names a directory") in text
      check root in text

  test "a blank override is no override":
    putEnv("CODETRACER_PYTHON_INTERPRETER", good)
    for blank in ["", "  "]:
      putEnv(PythonRecorderEnvVar, blank)
      check resolvePythonRecorder().command == viaGood

  test "a named interpreter without the module is an error, not a reason to use PATH":
    writeScript(onPath, "exit 0\n")
    for (interpreter, reason) in [(bare, "is not installed for interpreter"),
                                  (broken, "Failed to import")]:
      checkpoint("interpreter: " & interpreter)
      putEnv("CODETRACER_PYTHON_INTERPRETER", interpreter)
      let recorder = resolvePythonRecorder()
      check not recorder.found
      let text = recorder.errorLines.join("\n")
      checkpoint(text)
      check reason in text
      check interpreter in text
      check "chosen by CODETRACER_PYTHON_INTERPRETER" in text
    check "ImportError(1)" in resolvePythonRecorder().errorLines.join("\n")

  test "a named interpreter that does not exist is an error naming the variable":
    writeScript(onPath, "exit 0\n")
    putEnv("CODETRACER_PYTHON_INTERPRETER", root / "absent" / "python")
    let text = resolvePythonRecorder().errorLines.join("\n")
    check "CODETRACER_PYTHON_INTERPRETER is set to" in text
    check "does not resolve to a Python interpreter" in text

  test "the Python found on PATH runs the module when it has it":
    writeInterpreter(binDir / "python3", "ok")
    writeScript(onPath, "exit 0\n")
    check resolvePythonRecorder().command ==
      RecorderCommand(exe: binDir / "python3", args: @["-m", PythonRecorderModule])

  test "the command on PATH is the last resort, with or without a Python there":
    writeScript(onPath, "exit 0\n")
    check resolvePythonRecorder().command == RecorderCommand(exe: onPath)
    for status in ["missing", "error"]:
      writeInterpreter(binDir / "python3", status)
      check resolvePythonRecorder().command == RecorderCommand(exe: onPath)

  test "with nothing installed, every remedy named is one that works":
    for withPython in [false, true]:
      checkpoint("a Python on PATH: " & $withPython)
      if withPython:
        writeInterpreter(binDir / "python3", "missing")
      let recorder = resolvePythonRecorder()
      check not recorder.found
      let text = recorder.errorLines.join("\n")
      checkpoint(text)
      check "CODETRACER_PYTHON_INTERPRETER=" in text
      check (PythonRecorderEnvVar & "=") in text
      check "-m pip install ./codetracer-python-recorder" in text
      # The release on PyPI cannot be driven by `ct` (see `remedies`).
      check "pip install codetracer_python_recorder" notin text
    # ...and the two variables it names do work, from this very state.
    putEnv("CODETRACER_PYTHON_INTERPRETER", good)
    check resolvePythonRecorder().found
    delEnv("CODETRACER_PYTHON_INTERPRETER")
    putEnv(PythonRecorderEnvVar, standalone)
    check resolvePythonRecorder().found

  test "a real Python answers the import check":
    if hostPython.len == 0:
      skip()
    else:
      # A module of the right name on PYTHONPATH, then the same interpreter
      # with one that fails to import: the two answers the stand-ins imitate.
      let site = root / "site"
      createDir(site)
      let hadPath = existsEnv("PYTHONPATH")
      let oldPath = getEnv("PYTHONPATH")
      defer:
        if hadPath: putEnv("PYTHONPATH", oldPath) else: delEnv("PYTHONPATH")
      putEnv("PYTHONPATH", site)
      putEnv("PATH", savedPath)
      putEnv("CODETRACER_PYTHON_INTERPRETER", hostPython)
      writeFile(site / (PythonRecorderModule & ".py"), "")
      check resolvePythonRecorder().command.args == @["-m", PythonRecorderModule]
      writeFile(site / (PythonRecorderModule & ".py"),
                "raise ImportError('built for another Python, on purpose')\n")
      let text = resolvePythonRecorder().errorLines.join("\n")
      checkpoint(text)
      check "Failed to import" in text
      check "built for another Python, on purpose" in text
