## loop_recording_fixture.nim — a small Python loop, recorded with the REAL
## Python recorder when a real-engine suite asks for it.
##
## The materialized recordings in the tree (`examples/recordings/*/flow_test`)
## name their sources under a build path that no longer exists, so their
## flow windows carry no loops; `src/db-backend/trace` has no loop at all.
## Suites that need a loop line visited many times — the flow's iteration
## pins (`test_scratchpad_moment_refocus_vm`), Reverse Run to Cursor's
## "latest earlier visit" (`test_editor_context_menu_line_motions_vm`) —
## record `LoopProgram` here. A missing recorder RAISES: nothing skips.

import std/[os, osproc, tempfiles]

const
  LoopProgram* = """def accumulate(n):
    total = 0
    i = 1
    while i <= n:
        total += i
        i += 1
    return total


print(accumulate(9))
"""
    ## Line 5 (`total += i`) runs nine times, each with its own `total`;
    ## line 7 (`return total`) runs once, after the loop.
  LoopHeaderLine* = 4
  LoopBodyLine* = 5
  LoopReturnLine* = 7
  LoopSourceName* = "loop_moments.py"

proc fixtureRepoRoot(): string =
  var dir = currentSourcePath().parentDir
  while dir.len > 0:
    if dirExists(dir / "src" / "db-backend") and
       dirExists(dir / "src" / "frontend"):
      return dir
    let parent = dir.parentDir
    if parent == dir:
      break
    dir = parent
  raise newException(IOError,
    "could not locate codetracer repo root from " & currentSourcePath())

proc pythonRecorderInterpreter*(): string =
  ## The interpreter `ct` records Python with (`CODETRACER_PYTHON_INTERPRETER`,
  ## which the dev shell exports), else the checkout's recorder venv.
  result = getEnv("CODETRACER_PYTHON_INTERPRETER")
  if result.len == 0:
    result = fixtureRepoRoot() / ".python-recorder-venv" / "bin" / "python"
  if not fileExists(result):
    raise newException(IOError, "missing the Python recorder interpreter " &
      "(set CODETRACER_PYTHON_INTERPRETER, or let the dev shell create " &
      ".python-recorder-venv)")

proc recordLoopProgram*(): string =
  ## Records `LoopProgram` into a fresh temporary directory and returns the
  ## trace directory; the caller removes its parent when done.
  let dir = createTempDir("dm-loop-recording-", "")
  let source = dir / LoopSourceName
  writeFile(source, LoopProgram)
  let traceDir = dir / "trace"
  let (output, code) = execCmdEx(quoteShell(pythonRecorderInterpreter()) &
    " -m codetracer_python_recorder -o " & quoteShell(traceDir) & " " &
    quoteShell(source), workingDir = dir)
  if code != 0:
    raise newException(IOError, "recording " & source & " failed (exit " &
      $code & "):\n" & output)
  traceDir
