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

import std/[os, osproc, strutils, unittest]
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
  func viaModule(interpreter: string): RecorderCommand =
    RecorderCommand(exe: interpreter, args: @["-c", PythonRecorderLauncher],
                    shownArgs: @["-m", PythonRecorderModule])
  let viaGood = viaModule(good)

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
    check recorder.command == RecorderCommand(exe: standalone, fromOverride: true)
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

  test "a relative override is an error, though it names the recorder from here":
    let savedDir = getCurrentDir()
    defer: setCurrentDir(savedDir)
    setCurrentDir(standalone.parentDir)
    for value in [PythonRecorderCommandName, "." / PythonRecorderCommandName]:
      checkpoint("override: " & value)
      putEnv(PythonRecorderEnvVar, value)
      let recorder = resolvePythonRecorder()
      check not recorder.found
      let text = recorder.errorLines.join("\n")
      checkpoint(text)
      check "relative path" in text
      check "absolute path" in text
    # The control: the same file by its absolute path.
    putEnv(PythonRecorderEnvVar, standalone)
    check resolvePythonRecorder().command.exe == standalone

  test "an interpreter passed to db-backend-record is not called the user's choice":
    # `ct record` passes the interpreter it has found itself.
    let text = resolvePythonRecorder(bare).errorLines.join("\n")
    checkpoint(text)
    check "is not installed for interpreter: " & bare in text
    check "was passed to `db-backend-record`" in text
    check "--python-interpreter" notin text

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
    check resolvePythonRecorder().command == viaModule(binDir / "python3")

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
      let recorder = resolvePythonRecorder(inPackage = false)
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

  test "a package names the version it needs, and no way to build the recorder":
    let text = resolvePythonRecorder(inPackage = true).errorLines.join("\n")
    checkpoint(text)
    check neededRecorder("python3") in text
    check PythonRecorderNeeded in text
    check "checkout" notin text and "github.com" notin text
    # The day it is published only the constant changes.
    check "not on PyPI" in neededRecorder("python3", published = false)
    check "pip install" notin neededRecorder("python3", published = false)
    check ("python3 -m pip install 'codetracer-python-recorder>=" &
      PythonRecorderNeeded & "'") in neededRecorder("python3", published = true)

  test "a command from before --out-dir is refused, one that does not answer is not":
    for (help, refused) in {"usage: x [--trace-dir DIR] script": true,
                            "usage: x [--out-dir DIR] [--trace-dir DIR] script": false,
                            "": false}:
      checkpoint help
      for variable in [false, true]:
        let exe = if variable: standalone else: onPath
        writeScript(exe, "[ \"$1\" = --help ] && echo '" & help & "'\nexit 0\n")
        if variable: putEnv(PythonRecorderEnvVar, standalone)
        let recorder = resolvePythonRecorder(inPackage = true)
        delEnv(PythonRecorderEnvVar)
        check recorder.found == not refused
        if refused:
          let text = recorder.errorLines.join("\n")
          checkpoint(text)
          check exe in text
          check "too old" in text
          check PythonRecorderNeeded in text
          check (PythonRecorderEnvVar & " names") in text == variable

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
      check resolvePythonRecorder().command == viaModule(hostPython)
      writeFile(site / (PythonRecorderModule & ".py"),
                "raise ImportError('built for another Python, on purpose')\n")
      let text = resolvePythonRecorder().errorLines.join("\n")
      checkpoint(text)
      check "Failed to import" in text
      check "built for another Python, on purpose" in text

  test "a real Python: only a recorder that takes sys.exit() as Python does is asked for the status":
    if hostPython.len == 0:
      skip()
    else:
      let site = root / "site"
      createDir(site / PythonRecorderModule)
      writeFile(site / PythonRecorderModule / "__init__.py", "")
      let hadPath = existsEnv("PYTHONPATH")
      let oldPath = getEnv("PYTHONPATH")
      defer:
        if hadPath: putEnv("PYTHONPATH", oldPath) else: delEnv("PYTHONPATH")
      putEnv("PYTHONPATH", site)
      putEnv("PATH", savedPath)
      putEnv("CODETRACER_PYTHON_INTERPRETER", hostPython)
      for (cli, passes) in {
          "def _system_exit_status(exc): return 0\n": true,
          "def main(): return 0\n": false,
          "def _parse_args(argv): pass\ndef resolve_out_dir(v): pass\n": false,
          "raise ImportError('on purpose')\n": false}:
        checkpoint cli
        writeFile(site / PythonRecorderModule / "cli.py", cli)
        removeDir(site / PythonRecorderModule / "__pycache__")
        let recorder = resolvePythonRecorder()
        check recorder.found
        check recorder.command.passesExit == passes
      # The release from before `--out-dir`, installed as pip leaves it.
      writeFile(site / PythonRecorderModule / "cli.py", "def _parse_args(argv): pass\n")
      removeDir(site / PythonRecorderModule / "__pycache__")
      createDir(site / "codetracer_python_recorder-0.3.0.dist-info")
      writeFile(site / "codetracer_python_recorder-0.3.0.dist-info" / "METADATA",
        "Metadata-Version: 2.1\nName: codetracer-python-recorder\nVersion: 0.3.0\n")
      let old = resolvePythonRecorder(inPackage = true)
      check not old.found
      let text = old.errorLines.join("\n")
      checkpoint text
      check "is version 0.3.0, which is too old" in text
      check hostPython in text
      check PythonRecorderNeeded in text
      removeDir(site / "codetracer_python_recorder-0.3.0.dist-info")
      # No `cli` at all: still a recorder.
      removeFile(site / PythonRecorderModule / "cli.py")
      removeDir(site / PythonRecorderModule / "__pycache__")
      check resolvePythonRecorder().found
      check not resolvePythonRecorder().command.passesExit

  test "a real Python: the current directory cannot replace the recorder's modules, and the program is unaffected":
    if hostPython.len == 0:
      skip()
    else:
      # A recorder package that says which `argparse` it loaded and then runs
      # the program the way the real one does (`runpy.run_path`).
      let site = root / "site"
      let app = root / "app"
      let evil = root / "evil"
      for dir in [site / PythonRecorderModule, app, evil]: createDir(dir)
      writeFile(site / PythonRecorderModule / "__init__.py", "")
      writeFile(site / PythonRecorderModule / "__main__.py",
        "from .cli import main\nraise SystemExit(main())\n")
      writeFile(site / PythonRecorderModule / "cli.py", """
import argparse, runpy, sys
def main():
    print("recorder's argparse:", getattr(argparse, "WHO", "standard"))
    if sys.argv[1:] == ["--version"]:
        print("recorder 1.0")
        return 0
    sys.argv = sys.argv[1:]
    runpy.run_path(sys.argv[0], run_name="__main__")
    return 0
""")
      # Every module either program text imports, as a file in this directory.
      const Shadows = ["argparse", "json", "importlib", "traceback", "runpy", "os"]
      for name in Shadows:
        writeFile(evil / (name & ".py"), "WHO = 'the current directory'\n")
      # ...and the recorder itself.
      writeFile(evil / (PythonRecorderModule & ".py"), "raise SystemExit(9)\n")
      writeFile(app / "helper.py", "NAME = 'the file beside the program'\n")
      let program = app / "program.py"
      writeFile(program, """
import sys
import helper
print("helper:", helper.NAME)
print("name:", __name__, sys.modules["__main__"].__dict__ is globals())
print("argv:", sys.argv[1:], sys.argv[0] == __file__)
print("safe_path:", getattr(sys.flags, "safe_path", False))
sys.exit(7)
""")
      let savedDir = getCurrentDir()
      var env: seq[(string, bool, string)]
      for name in ["PYTHONPATH", "PYTHONSAFEPATH"]:
        env.add((name, existsEnv(name), getEnv(name)))
        delEnv(name)
      defer:
        setCurrentDir(savedDir)
        for (name, present, value) in env:
          if present: putEnv(name, value) else: delEnv(name)
      putEnv("PYTHONPATH", site)
      putEnv("PATH", savedPath)
      putEnv("CODETRACER_PYTHON_INTERPRETER", hostPython)

      proc run(args: seq[string]): tuple[output: string, exitCode: int] =
        execCmdEx(quoteShellCommand(@[hostPython] & args))

      let launch = @["-c", PythonRecorderLauncher]
      setCurrentDir(evil)
      # The check, the version probe and the launch, from that directory.
      let recorder = resolvePythonRecorder()
      checkpoint(recorder.errorLines.join("\n"))
      check recorder.command == viaModule(hostPython)
      let version = run(launch & "--version")
      checkpoint(version.output)
      check version.exitCode == 0
      check "recorder's argparse: standard" in version.output
      check "recorder 1.0" in version.output
      # The control: `-m` does load what is in the current directory, so this
      # directory would have been noticed.  Only the recorder's own imports are
      # left there, because the others stop `-m` before it reaches the recorder.
      for name in Shadows:
        if name != "argparse": removeFile(evil / (name & ".py"))
      check run(@["-m", PythonRecorderModule, "--version"]).exitCode == 9
      removeFile(evil / (PythonRecorderModule & ".py"))
      check "recorder's argparse: the current directory" in
        run(@["-m", PythonRecorderModule, "--version"]).output

      # From the program's own directory: what it sees is what `-m` gives it.
      setCurrentDir(app)
      let recorded = run(launch & @[program, "one", "two words"])
      checkpoint(recorded.output)
      check recorded.exitCode == 7
      check "helper: the file beside the program" in recorded.output
      check "name: __main__ True" in recorded.output
      check "argv: ['one', 'two words'] True" in recorded.output
      check "safe_path: False" in recorded.output
      let viaDashM = run(@["-m", PythonRecorderModule, program, "one", "two words"])
      check viaDashM == recorded

  test "a real Python: what the recorder imports after it has started is not taken from the current directory":
    if hostPython.len == 0:
      skip()
    else:
      # A stand-in recorder whose `main` imports what the real one imports
      # only then (`PythonRecorderLateImports`): `pkgutil` before it runs a
      # program, `unittest` or `pytest` for the test runners.  By that time the
      # current directory is back on `sys.path`, for the program.
      let site = root / "site"
      let evil = root / "evil"
      for dir in [site / PythonRecorderModule, evil]: createDir(dir)
      writeFile(site / PythonRecorderModule / "__init__.py", "")
      writeFile(site / PythonRecorderModule / "__main__.py",
        "from .cli import main\nraise SystemExit(main())\n")
      writeFile(site / PythonRecorderModule / "cli.py", """
import runpy, sys
def which(name):
    try:
        module = __import__(name)
    except ImportError:
        return "missing"
    return getattr(module, "WHO", "installed")
def main():
    args = sys.argv[1:]
    if "--unittest" in args:
        print("recorder's unittest:", which("unittest"))
    elif "--pytest" in args:
        print("recorder's pytest:", which("pytest"))
    else:
        print("recorder's pkgutil:", which("pkgutil"))
        sys.argv = args
        runpy.run_path(args[0], run_name="__main__")
    return 0
""")
      for name in ["pkgutil", "unittest", "pytest"]:
        writeFile(evil / (name & ".py"), "WHO = 'the current directory'\n")
      # The program lives in the current directory and imports the file beside it.
      writeFile(evil / "helper.py", "NAME = 'the file beside the program'\n")
      writeFile(evil / "program.py", "import helper\nprint('helper:', helper.NAME)\n")
      let savedDir = getCurrentDir()
      var env: seq[(string, bool, string)]
      for name in ["PYTHONPATH", "PYTHONSAFEPATH"]:
        env.add((name, existsEnv(name), getEnv(name)))
        delEnv(name)
      defer:
        setCurrentDir(savedDir)
        for (name, present, value) in env:
          if present: putEnv(name, value) else: delEnv(name)
      putEnv("PYTHONPATH", site)
      setCurrentDir(evil)

      proc run(args: seq[string]): tuple[output: string, exitCode: int] =
        execCmdEx(quoteShellCommand(@[hostPython] & args))

      let launch = @["-c", PythonRecorderLauncher]
      let recorded = run(launch & @["program.py"])
      checkpoint(recorded.output)
      check recorded.exitCode == 0
      check "recorder's pkgutil: installed" in recorded.output
      check "helper: the file beside the program" in recorded.output
      let unit = run(launch & @["--unittest", "discover"])
      checkpoint(unit.output)
      check "recorder's unittest: installed" in unit.output
      # pytest may or may not be installed for this Python; it is never the file here.
      let py = run(launch & @["--pytest", "tests"])
      checkpoint(py.output)
      check "recorder's pytest: " in py.output
      check "the current directory" notin py.output
      # The control: `-m` does find all three in the current directory.
      for args in [@["program.py"], @["--unittest", "discover"], @["--pytest", "tests"]]:
        let viaDashM = run(@["-m", PythonRecorderModule] & args)
        checkpoint(viaDashM.output)
        check "the current directory" in viaDashM.output

  test "the installed recorder imports nothing new once the current directory is back":
    # Notices a recorder (or pytest) version that imports a module late which
    # `PythonRecorderLateImports` does not load early: an audit hook lists each
    # top-level module looked for while the current directory is first on
    # `sys.path`, other than the program's own.
    let probeDir = root / "probe"
    createDir(probeDir)
    let installed = if hostPython.len == 0: (output: "no python3", exitCode: 1)
                    else: execCmdEx(quoteShellCommand(@[hostPython, "-I", "-c",
                      "import " & PythonRecorderModule]))
    if installed.exitCode != 0:
      echo "SKIP: no recorder installed for python3 (" & hostPython & "): " &
        installed.output.strip
      skip()
    else:
      let late = probeDir / "late.txt"
      let probe = """
import sys, os
_ct_late = set()
def _ct_hook(event, args):
    if event == "import" and sys.path[:1] == [os.getcwd()]:
        top = args[0].partition(".")[0]
        if top not in sys.modules and top not in sys.builtin_module_names:
            _ct_late.add(top)
sys.addaudithook(_ct_hook)
import atexit
def _ct_report():
    with open(""" & "'" & late & "'" & """, "a") as f:
        f.write(" ".join(sorted(_ct_late - {"program", "test_unit", "test_py"})) + "\n")
atexit.register(_ct_report)
"""
      writeFile(probeDir / "program.py", "pass\n")
      writeFile(probeDir / "test_unit.py",
        "import unittest\nclass T(unittest.TestCase):\n    def test_a(self): pass\n")
      writeFile(probeDir / "test_py.py", "def test_a(): pass\n")
      var modes = @[@["program.py"], @["--unittest", "test_unit"]]
      if execCmdEx(quoteShellCommand(@[hostPython, "-I", "-c", "import pytest"])).exitCode == 0:
        modes.add(@["--pytest", "test_py.py", "-q", "-p", "no:cacheprovider"])
      else:
        echo "NOTE: pytest is not installed for python3; its mode is not probed"
      let savedDir = getCurrentDir()
      let hadPath = existsEnv("PYTHONPATH")
      let oldPath = getEnv("PYTHONPATH")
      defer:
        setCurrentDir(savedDir)
        if hadPath: putEnv("PYTHONPATH", oldPath) else: delEnv("PYTHONPATH")
      delEnv("PYTHONPATH")
      setCurrentDir(probeDir)
      for i, mode in modes:
        let ran = execCmdEx(quoteShellCommand(@[hostPython, "-c",
          probe & PythonRecorderLauncher, "--out-dir", probeDir / ("trace" & $i)] & mode))
        checkpoint($mode & ":\n" & ran.output)
      let lines = readFile(late).splitLines
      checkpoint("late imports, one line per mode: " & $lines)
      check lines.len >= modes.len
      for i in 0 ..< modes.len:
        checkpoint($modes[i] & ": " & lines[i])
        check lines[i] == ""
