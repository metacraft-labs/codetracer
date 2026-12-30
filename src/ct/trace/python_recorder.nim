## python_recorder.nim
##
## Which command records a Python program: the ONE answer that `ct record`,
## `ct record-test` and `db-backend-record` all use, for the check that a
## recorder is present, for the process that is started, for `--version`, and
## for what the user is told when there is none.
##
## Python has its own module because its recorder is the only one that lives
## INSIDE the user's language runtime: it is a CPython extension, tied to one
## interpreter's ABI, so "is it installed" is a question about an interpreter
## rather than about `PATH`.  The check used to ask the interpreter while the
## launch searched `PATH` for the console script, so an interpreter that had
## just been accepted could not be used, and neither variable named in the
## resulting error had any effect.
##
## The order:
##
## 1. ``CODETRACER_PYTHON_RECORDER_PATH``, an executable.  When it is set it
##    decides: a path that is relative, does not exist or is not executable is
##    an error naming the variable, never a reason to try the next step.  (A
##    relative path would name another file in each directory `ct` is run
##    from.)  A DIRECTORY is
##    the exception.  Test and CI tooling uses the same variable for the
##    recorder's repository, so it is an answer to another question: it is
##    reported (``PythonRecorder.note``) and the search goes on.
## 2. The module ``codetracer_python_recorder`` of an interpreter that can import
##    it, started by ``PythonRecorderLauncher``.  An interpreter the user NAMED (an environment
##    variable, or ``db-backend-record --python-interpreter``) also decides:
##    recording under a different Python than the one asked for would be the
##    same silent fall-through.
## 3. ``codetracer-python-recorder`` on ``PATH``, when no interpreter was named
##    and the one found on ``PATH`` (if any) lacks the module.
##
## The environment is read when the question is asked, not at module
## initialisation as `paths.nim` does for its overrides.  `ct` loads
## ``--env-file`` in between, and `db-backend-record` inherits the result:
## reading early would let the two processes give different answers.

import ../../common/tool_lookup
import std/[json, os, osproc, strutils]
import ../../common/paths
import recorder_dispatch, recorder_version_probe

const
  PythonRecorderModule* = "codetracer_python_recorder"
  PythonRecorderCommandName* = "codetracer-python-recorder"
  PythonRecorderEnvVar* = "CODETRACER_PYTHON_RECORDER_PATH"
  PythonRecorderNeeded* = "0.4.0"
    ## The first release that works with this `ct`. The one place it stands in.
  PythonRecorderOnPyPI* = false
    ## Whether ``PythonRecorderNeeded`` is published. On the day it is, this is
    ## what changes: the messages then say how to install it.
  InterpreterOption = "--python-interpreter"
  PythonInterpreterEnvVars* = [
    "CODETRACER_PYTHON_INTERPRETER",
    "PYTHON_EXECUTABLE",
    "PYTHONEXECUTABLE",
    "PYTHON"
  ]
  PythonWithoutCwd = """
import sys
cwd_first = sys.path[:1] == [""]
if cwd_first:
    del sys.path[0]
"""
    ## What every program `ct` passes to ``python -c`` starts with.  ``-c`` and
    ## ``-m`` put the current directory first on ``sys.path``.  It is there for
    ## the recorded program's own files; the recorder's modules are loaded
    ## without it.  ``sys`` is built in, so importing it needs no path.
    ## ``cwd_first`` is false when the user has already switched that
    ## entry off (``PYTHONSAFEPATH``).
  PythonRecorderLateImports = """
def _ct_load_early(name):
    try:
        __import__(name)
    except ImportError:
        sys.modules[name] = None
_ct_load_early("pkgutil")
if "--unittest" in sys.argv:
    _ct_load_early("unittest")
if "--pytest" in sys.argv:
    _ct_load_early("pytest")
    for _ct_plugin in getattr(sys.modules.get("_pytest.config"), "default_plugins", ()):
        _ct_load_early("_pytest." + _ct_plugin)
    for _ct_name in ("pdb", "readline", "pygments"):
        _ct_load_early(_ct_name)
"""
    ## The modules the recorder imports only after it has started, while the
    ## current directory is back on ``sys.path``: loaded here, before it is.
    ## A submodule is found through its package, so only top-level names are
    ## listed.  Measured with codetracer-python-recorder 0.3.0 and pytest 8.4
    ## (the modules new in ``sys.modules`` between this point and the end of a
    ## recording, on the normal, error and exit paths): ``pkgutil`` (``runpy``,
    ## when the program starts); ``unittest`` for ``--unittest``; for
    ## ``--pytest``, pytest, its built-in plugins, and what they load while
    ## running (``pdb``, ``readline``, ``pygments``).  A module that cannot be
    ## imported is recorded as missing (``None``), so the later import fails
    ## the same way as the early one.
    ## Third-party pytest plugins are not loaded here: that would bypass
    ## ``-p no:<plugin>`` and ``PYTEST_DISABLE_PLUGIN_AUTOLOAD``.
    ## ``python_recorder_test`` checks the list against the installed recorder.
  PythonRecorderLauncher* = PythonWithoutCwd & """
from codetracer_python_recorder.cli import main
""" & PythonRecorderLateImports & """
if cwd_first:
    import os
    sys.path.insert(0, os.getcwd())
sys.argv[0] = "codetracer-python-recorder"
sys.exit(main())
"""
    ## ``python -m codetracer_python_recorder``, except that the current
    ## directory is off ``sys.path`` while the recorder's own modules load.  It
    ## is then put back where ``-m`` has it, because the program or the tests
    ## being recorded may be found through it.  ``cli.main`` is also what the
    ## ``codetracer-python-recorder`` command calls.
    ##
    ## Not ``python -P -m``: ``-P`` stays in force for the recorded program,
    ## which then cannot import a file beside it, and Python before 3.11 does
    ## not know the option.
  PythonRecorderCheckPrefix* = "CODETRACER_PYTHON_RECORDER_CHECK::"
    ## Marks the import check's answer in the interpreter's output, which may
    ## also carry whatever the user's site customisation prints.

type
  PythonRecorder* = object
    ## The answer.  Exactly one of ``command.exe`` and ``errorLines`` is
    ## non-empty.
    command*: RecorderCommand
    interpreter*: string
      ## the interpreter whose module ``command`` runs; "" when ``command`` is
      ## an executable of its own
    version*: string
      ## of the installed recorder package, "" when it does not say
    note*: string
      ## something the user should know about a command that WAS found, ready to
      ## print; "" when there is nothing.  `db-backend-record` prints it, and
      ## `ct`, which starts that process, does not, so it appears once.
    errorLines*: seq[string]
      ## why there is no recorder and what to do about it, ready to print

  PythonInterpreter = object
    path: string      ## "" when none was found, or when ``error`` is set
    namedBy: string
      ## the variable or option that names it; "" when it was found on ``PATH``
    error: string

  ModuleStatus = enum
    msPresent, msMissing, msError

  ModuleCheck = object
    status: ModuleStatus
    diagnostics: string
    tooOld: bool
      ## the recorder has no `--out-dir`, which `ct` passes. Asked of the module
      ## like ``passesExit``, and for the same reason.
    version: string
      ## of the installed package, "" when it has none. The releases before
      ## `--out-dir` have no `--version` either, so it is not asked that way.
    passesExit: bool
      ## the recorder can end with the program's status and takes `sys.exit()`
      ## as Python does. Asked of the module: recorders with and without it call
      ## themselves 0.3.0. One without it would turn a program that succeeds
      ## with a bare `sys.exit()` into a failed one.

func found*(recorder: PythonRecorder): bool =
  recorder.command.exe.len > 0

func stripEnclosingQuotes(value: string): string =
  ## Remove a single layer of matching quotes from ``value`` if present.
  if value.len >= 2:
    let first = value[0]
    let last = value[^1]
    if (first == '"' and last == '"') or (first == '\'' and last == '\''):
      return value[1..^2]
  value

proc resolveInterpreterCandidate(candidate: string): string =
  ## Best-effort resolution of an interpreter command or path to an absolute path.
  var trimmed = candidate.strip()
  if trimmed.len == 0:
    return ""

  trimmed = stripEnclosingQuotes(trimmed)
  trimmed = expandTilde(trimmed)

  let hasPathSeparator = trimmed.contains({'/', '\\'})
  if hasPathSeparator:
    try:
      if fileExists(trimmed):
        if trimmed.isAbsolute():
          return trimmed
        else:
          return absolutePath(trimmed)
    except CatchableError:
      discard

  # `followSymlinks=false`: a venv's `python` is a symlink to the base
  # interpreter, and following it would leave the venv.
  let direct = findTool(trimmed)
  if direct.len > 0:
    return direct

  let wsIdx = trimmed.find({' ', '\t'})
  if wsIdx != -1:
    let head = trimmed[0 ..< wsIdx]
    let headResolved = findTool(head)
    if headResolved.len > 0:
      return headResolved

  ""

func overridePath(value: string): string =
  stripEnclosingQuotes(value.strip())

proc resolvePythonInterpreter(named: string): PythonInterpreter =
  ## ``named`` is the ``--python-interpreter`` value ("" when not given).  A
  ## named interpreter must resolve; the search of ``PATH`` is only for a user
  ## who named none.
  var candidates: seq[(string, string)] = @[(InterpreterOption, named)]
  for envName in PythonInterpreterEnvVars:
    candidates.add((envName, getEnv(envName, "")))

  for (name, value) in candidates:
    if value.len > 0:
      # Only a path typed as the option may be relative.
      let problem = if name == InterpreterOption: ""
                    else: relativePathProblem(name, overridePath(value).expandTilde)
      if problem.len > 0:
        return PythonInterpreter(namedBy: name, error: problem)
      let resolved = resolveInterpreterCandidate(value)
      if resolved.len > 0:
        return PythonInterpreter(path: resolved, namedBy: name)
      let trimmedValue = value.strip()
      let presentedValue = if trimmedValue.len > 0: trimmedValue else: value
      return PythonInterpreter(namedBy: name, error: name & " is set to '" &
        presentedValue & "' but it does not resolve to a Python interpreter. " &
        "Update it, or leave it unset to use the Python on PATH.")

  for binary in ["python3", "python", "py"]:
    let resolved = resolveInterpreterCandidate(binary)
    if resolved.len > 0:
      return PythonInterpreter(path: resolved)

proc checkModule(interpreter: string): ModuleCheck =
  ## Ask ``interpreter`` to import the recorder.  Importing, rather than only
  ## finding it, is what catches an extension built for another Python.
  let script = PythonWithoutCwd & """
import importlib, importlib.util, json, traceback

result = {"status": "ok"}
try:
    if importlib.util.find_spec("$1") is None:
        result["status"] = "missing"
    else:
        importlib.import_module("$1")
        try:
            cli = importlib.import_module("$1.cli")
            result["passes_exit"] = hasattr(cli, "_system_exit_status")
            result["too_old"] = hasattr(cli, "_parse_args") and not hasattr(cli, "resolve_out_dir")
            from importlib import metadata
            result["version"] = metadata.version("$3")
        except Exception:
            pass
except Exception as exc:
    result["status"] = "error"
    result["error"] = repr(exc)
    result["traceback"] = traceback.format_exc()

print("$2" + json.dumps(result))
""" % [PythonRecorderModule, PythonRecorderCheckPrefix, PythonRecorderCommandName]
  var lines: seq[string]
  try:
    let process = startProcess(
      interpreter, args = @["-c", script], options = {poStdErrToStdOut})
    lines = process.readLines[0]
  except CatchableError as launchError:
    return ModuleCheck(status: msError,
      diagnostics: "could not run it: " & launchError.msg)

  for line in lines:
    if not line.startsWith(PythonRecorderCheckPrefix):
      continue
    try:
      let node = parseJson(line[PythonRecorderCheckPrefix.len .. ^1])
      case node{"status"}.getStr()
      of "ok":
        return ModuleCheck(status: msPresent,
                           tooOld: node{"too_old"}.getBool(false),
                           version: node{"version"}.getStr(),
                           passesExit: node{"passes_exit"}.getBool(false))
      of "missing":
        return ModuleCheck(status: msMissing)
      else:
        return ModuleCheck(status: msError,
          diagnostics: (node{"error"}.getStr() & "\n" &
                        node{"traceback"}.getStr()).strip())
    except CatchableError as parseError:
      return ModuleCheck(status: msError,
        diagnostics: "unreadable answer: " & parseError.msg & "\n" & line)
  # No answer at all: not a Python 3, or it died before the `print`.
  ModuleCheck(status: msError, diagnostics: lines.join("\n"))

proc overrideExecutable(path: string): string =
  ## The file that starting ``path`` runs.  On Windows a program is usually
  ## named without its extension, and ``fileExists`` does not add one.
  when defined(windows):
    if not fileExists(path):
      for extension in ExeExts:
        if fileExists(path & "." & extension):
          return path & "." & extension
  path

proc overrideProblem(path: string): string =
  ## Why ``path``, which is not a directory, cannot be started as the recorder;
  ## "" when it can.
  if not path.isAbsolute:
    return "that is a relative path, which would name another file in each " &
      "directory `ct` is run from"
  if not fileExists(path):
    return "there is no such file"
  when defined(windows):
    # Windows has no executable bit (`getFilePermissions` always reports one):
    # the extension decides.
    let extension = path.splitFile.ext.strip(chars = {'.'}).toLowerAscii
    if extension notin ExeExts:
      return "that is not a program (.exe, .cmd or .bat)"
  try:
    if {fpUserExec, fpGroupExec, fpOthersExec} * getFilePermissions(path) == {}:
      return "that file is not executable"
  except OSError as error:
    return "that file cannot be inspected: " & error.msg
  ""

func neededRecorder*(python: string, published = PythonRecorderOnPyPI): string =
  ## What a package says about where the recorder comes from.
  if published:
    "help: install it: `" & python & " -m pip install '" &
      PythonRecorderCommandName & ">=" & PythonRecorderNeeded & "'`"
  else:
    "help: this package needs " & PythonRecorderCommandName & " " &
      PythonRecorderNeeded & " or newer, which was not on PyPI when this " &
      "package was made."

func remedies(interpreter: string, inPackage: bool): seq[string] =
  ## What to do when no recorder was found.  Each line works by itself.
  ##
  ## Installing is described as "from a checkout" on purpose.  The newest
  ## release on PyPI when this was written (0.3.0) names its output directory
  ## `--trace-dir`, not the `--out-dir` that `ct` passes, so `pip install
  ## codetracer_python_recorder` ends in a recorder `ct` cannot run.
  let python = if interpreter.len > 0: quoteShell(interpreter) else: "python3"
  @[if inPackage: neededRecorder(python)
    else: "help: install the recorder for that interpreter: in a checkout of " &
      "https://github.com/metacraft-labs/codetracer-python-recorder run `" &
      python & " -m pip install ./codetracer-python-recorder`",
    "help: or set CODETRACER_PYTHON_INTERPRETER=/path/to/python to use an " &
      "interpreter that has the `" & PythonRecorderModule & "` module",
    "help: or set " & PythonRecorderEnvVar & "=/path/to/" &
      PythonRecorderCommandName & " to use that executable"]

func tooOldLines(what, version, interpreter: string, inPackage: bool): seq[string] =
  let found = if version.len > 0: " is version " & version & ", which" else: ""
  @["error: " & what & found & " is too old for this `ct`: it needs " &
    PythonRecorderNeeded & " or newer."] &
    remedies(interpreter, inPackage)

proc commandTooOld(exe: string): bool =
  ## Whether the command is a recorder from before `--out-dir`. One that does
  ## not answer is not refused for it.
  let help = recorderAnswer(exe, "--help")
  "--trace-dir" in help and "--out-dir" notin help

proc resolveOverride(value: string, inPackage: bool): PythonRecorder =
  let path = overrideExecutable(expandTilde(overridePath(value)))
  let problem = overrideProblem(path)
  if problem.len == 0 and commandTooOld(path):
    return PythonRecorder(errorLines: tooOldLines("the recorder " & path &
      ", which " & PythonRecorderEnvVar & " names,", "", "", inPackage))
  if problem.len == 0:
    return PythonRecorder(
      command: RecorderCommand(exe: path, fromOverride: true))
  PythonRecorder(errorLines: @[
    "error: " & PythonRecorderEnvVar & " is set to '" & value & "', but " &
      problem & ".",
    "help: set it to the absolute path of the recorder's executable (a file named `" &
      PythonRecorderCommandName & "` in the `bin` directory of the Python " &
      "environment it is installed in), or unset it to use the recorder " &
      "installed for your Python interpreter."])

proc resolveInstalled(namedInterpreter: string, inPackage: bool): PythonRecorder =
  ## Steps 2 and 3 of the header: the recorder to use when no override names an
  ## executable.
  let interpreter = resolvePythonInterpreter(namedInterpreter)
  if interpreter.error.len > 0:
    return PythonRecorder(errorLines: @["error: " & interpreter.error])

  var check = ModuleCheck(status: msMissing)
  if interpreter.path.len > 0:
    check = checkModule(interpreter.path)
    if check.status == msPresent and check.tooOld:
      return PythonRecorder(errorLines: tooOldLines(
        PythonRecorderCommandName & " for " & interpreter.path, check.version,
        interpreter.path, inPackage))
    if check.status == msPresent:
      return PythonRecorder(
        command: RecorderCommand(exe: interpreter.path,
                                 passesExit: check.passesExit,
                                 args: @["-c", PythonRecorderLauncher],
                                 shownArgs: @["-m", PythonRecorderModule]),
        interpreter: interpreter.path, version: check.version)

  if interpreter.namedBy.len == 0:
    let onPath = findTool(PythonRecorderCommandName)
    if onPath.len > 0:
      if commandTooOld(onPath):
        return PythonRecorder(errorLines: tooOldLines("the recorder " & onPath,
          "", interpreter.path, inPackage))
      return PythonRecorder(command: RecorderCommand(exe: onPath))

  if interpreter.path.len == 0:
    result.errorLines.add("error: no Python interpreter and no `" &
      PythonRecorderCommandName & "` was found on PATH.")
  elif check.status == msMissing:
    result.errorLines.add("error: Python module `" & PythonRecorderModule &
      "` is not installed for interpreter: " & interpreter.path)
  else:
    result.errorLines.add("error: Failed to import `" & PythonRecorderModule &
      "` using interpreter: " & interpreter.path)
  if interpreter.path.len > 0:
    if check.diagnostics.len > 0:
      result.errorLines.add(check.diagnostics)
    result.errorLines.add(
      if interpreter.namedBy == InterpreterOption:
        # `ct` passes the interpreter it has chosen, so the user may never
        # have typed the option.
        "note: that interpreter was passed to `db-backend-record`."
      elif interpreter.namedBy.len > 0:
        "note: that interpreter was chosen by " & interpreter.namedBy & "."
      else:
        "note: that interpreter was found on PATH, and no `" &
          PythonRecorderCommandName & "` was.")
  result.errorLines.add(remedies(interpreter.path, inPackage))

proc resolvePythonRecorder*(namedInterpreter = "";
                            inPackage = not developmentCheckout()): PythonRecorder =
  ## The command that records a Python program, or why there is none.  See the
  ## header for the order.
  let overrideValue = getEnv(PythonRecorderEnvVar, "")
  # Set-but-blank counts as unset, as it does for the interpreter variables:
  # `VAR= ct record ...` is how a shell user switches an override off.
  if overrideValue.strip().len == 0:
    return resolveInstalled(namedInterpreter, inPackage)
  if not dirExists(expandTilde(overridePath(overrideValue))):
    return resolveOverride(overrideValue, inPackage)

  result = resolveInstalled(namedInterpreter, inPackage)
  let problem = "note: " & PythonRecorderEnvVar &
    " names a directory, not a recorder executable"
  if not result.found:
    # Right after the error itself: it may well be what the user got wrong.
    result.errorLines.insert(
      problem & ", so it was not used: " & overrideValue, 1)
  elif result.interpreter.len > 0:
    result.note = problem & "; using the interpreter instead"
  else:
    result.note = problem & "; using `" & result.command.exe &
      "` from PATH instead"
