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
##    decides: a path that does not exist or is not executable is an error
##    naming the variable, never a reason to try the next step.  A DIRECTORY is
##    the exception.  Test and CI tooling uses the same variable for the
##    recorder's repository, so it is an answer to another question: it is
##    reported (``PythonRecorder.note``) and the search goes on.
## 2. ``<interpreter> -m codetracer_python_recorder``, when the interpreter
##    can import the module.  An interpreter the user NAMED (an environment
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

import std/[json, os, osproc, strutils]
import ../../common/paths
import recorder_dispatch

const
  PythonRecorderModule* = "codetracer_python_recorder"
  PythonRecorderCommandName* = "codetracer-python-recorder"
  PythonRecorderEnvVar* = "CODETRACER_PYTHON_RECORDER_PATH"
  PythonInterpreterEnvVars* = [
    "CODETRACER_PYTHON_INTERPRETER",
    "PYTHON_EXECUTABLE",
    "PYTHONEXECUTABLE",
    "PYTHON"
  ]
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
  if hasPathSeparator or trimmed.startsWith("."):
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
  let direct = findExe(trimmed, followSymlinks=false)
  if direct.len > 0:
    return direct

  let wsIdx = trimmed.find({' ', '\t'})
  if wsIdx != -1:
    let head = trimmed[0 ..< wsIdx]
    let headResolved = findExe(head, followSymlinks=false)
    if headResolved.len > 0:
      return headResolved

  ""

proc resolvePythonInterpreter(named: string): PythonInterpreter =
  ## ``named`` is the ``--python-interpreter`` value ("" when not given).  A
  ## named interpreter must resolve; the search of ``PATH`` is only for a user
  ## who named none.
  var candidates: seq[(string, string)] = @[("--python-interpreter", named)]
  for envName in PythonInterpreterEnvVars:
    candidates.add((envName, getEnv(envName, "")))

  for (name, value) in candidates:
    if value.len > 0:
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
  let script = """
import importlib, importlib.util, json, traceback

result = {"status": "ok"}
try:
    if importlib.util.find_spec("$1") is None:
        result["status"] = "missing"
    else:
        importlib.import_module("$1")
except Exception as exc:
    result["status"] = "error"
    result["error"] = repr(exc)
    result["traceback"] = traceback.format_exc()

print("$2" + json.dumps(result))
""" % [PythonRecorderModule, PythonRecorderCheckPrefix]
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
        return ModuleCheck(status: msPresent)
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

proc overrideProblem(path: string): string =
  ## Why ``path``, which is not a directory, cannot be started as the recorder;
  ## "" when it can.
  if not fileExists(path):
    return "there is no such file"
  try:
    if {fpUserExec, fpGroupExec, fpOthersExec} * getFilePermissions(path) == {}:
      return "that file is not executable"
  except OSError as error:
    return "that file cannot be inspected: " & error.msg
  ""

func overridePath(value: string): string =
  stripEnclosingQuotes(value.strip())

proc resolveOverride(value: string): PythonRecorder =
  let path = expandTilde(overridePath(value))
  let problem = overrideProblem(path)
  if problem.len == 0:
    return PythonRecorder(command: RecorderCommand(exe: absolutePath(path)))
  PythonRecorder(errorLines: @[
    "error: " & PythonRecorderEnvVar & " is set to '" & value & "', but " &
      problem & ".",
    "help: set it to the recorder's executable (a file named `" &
      PythonRecorderCommandName & "` in the `bin` directory of the Python " &
      "environment it is installed in), or unset it to use the recorder " &
      "installed for your Python interpreter."])

func remedies(interpreter: string): seq[string] =
  ## What to do when no recorder was found.  Each line works by itself.
  ##
  ## Installing is described as "from a checkout" on purpose.  The newest
  ## release on PyPI when this was written (0.3.0) names its output directory
  ## `--trace-dir`, not the `--out-dir` that `ct` passes, so `pip install
  ## codetracer_python_recorder` ends in a recorder `ct` cannot run.
  let python = if interpreter.len > 0: quoteShell(interpreter) else: "python3"
  @["help: install the recorder for that interpreter: in a checkout of " &
      "https://github.com/metacraft-labs/codetracer-python-recorder run `" &
      python & " -m pip install ./codetracer-python-recorder`",
    "help: or set CODETRACER_PYTHON_INTERPRETER=/path/to/python to use an " &
      "interpreter that has the `" & PythonRecorderModule & "` module",
    "help: or set " & PythonRecorderEnvVar & "=/path/to/" &
      PythonRecorderCommandName & " to use that executable"]

proc resolveInstalled(namedInterpreter: string): PythonRecorder =
  ## Steps 2 and 3 of the header: the recorder to use when no override names an
  ## executable.
  let interpreter = resolvePythonInterpreter(namedInterpreter)
  if interpreter.error.len > 0:
    return PythonRecorder(errorLines: @["error: " & interpreter.error])

  var check = ModuleCheck(status: msMissing)
  if interpreter.path.len > 0:
    check = checkModule(interpreter.path)
    if check.status == msPresent:
      return PythonRecorder(
        command: RecorderCommand(exe: interpreter.path,
                                 args: @["-m", PythonRecorderModule]),
        interpreter: interpreter.path)

  if interpreter.namedBy.len == 0:
    let onPath = findTool(PythonRecorderCommandName)
    if onPath.len > 0:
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
      if interpreter.namedBy.len > 0:
        "note: that interpreter was chosen by " & interpreter.namedBy & "."
      else:
        "note: that interpreter was found on PATH, and no `" &
          PythonRecorderCommandName & "` was.")
  result.errorLines.add(remedies(interpreter.path))

proc resolvePythonRecorder*(namedInterpreter = ""): PythonRecorder =
  ## The command that records a Python program, or why there is none.  See the
  ## header for the order.
  let overrideValue = getEnv(PythonRecorderEnvVar, "")
  # Set-but-blank counts as unset, as it does for the interpreter variables:
  # `VAR= ct record ...` is how a shell user switches an override off.
  if overrideValue.strip().len == 0:
    return resolveInstalled(namedInterpreter)
  if not dirExists(expandTilde(overridePath(overrideValue))):
    return resolveOverride(overrideValue)

  result = resolveInstalled(namedInterpreter)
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
