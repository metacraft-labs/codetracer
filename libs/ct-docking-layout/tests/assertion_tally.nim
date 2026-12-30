## Whole-run assertion tallies for `std/unittest` files.
##
## Many codetracer test files count their own assertions: a `ck` template
## increments a module-level counter before each `check`, and the file
## declares how many it expects (`const ExpectedAssertions = <n>`). Comparing
## the two catches a test that returned early, or a check that was deleted,
## which unittest's per-test `[OK]` lines cannot show.
##
## That comparison is only true of a run that executed every test. `ct test`
## (and reprobuild) list a binary's tests and run each one alone, in its own
## process, through the tests entry the codetracer Nim fork's `std/unittest`
## answers (`<binary> --entrypoint=tests --run-exact=<name>`; see "Tests entry"
## in `lib/pure/unittest.nim` on the `codetracer` branch of
## https://github.com/metacraft-labs/nim). A tally written as a `test` of its
## own is then run with no other test before it, sees a count of zero and
## fails, although nothing is wrong. Every test must stand alone, so the tally
## is not a test: it is a check the program makes after its last test, and
## only when that run executed every test.
##
## Usage, at the place in the module where every test has run (normally the
## end of the file):
##
## ```nim
## whenEveryTestRan "assertion count":
##   echo "CHECKS: " & $countedAssertions
##   check countedAssertions == ExpectedAssertions
## ```
##
## `std/unittest` runs each `test` where it is declared, so code after the last
## `suite` runs after every test has. A failing `check` in the body is
## reported by unittest as usual ("Check failed: ..."), and the body's failure
## is also printed as `  [FAILED] <name>` and gives the process exit code 1,
## the way a failing test does. `CHECKS: <n>` lines printed by the body are
## what `ci/lib/run-nim-test-lane.sh` reads as the file's runtime count.
##
## The failure is seen through unittest's own reporting hook (an
## `OutputFormatter` whose `failureOccurred` unittest calls for every failed
## `check`, `require` or `fail`), not only through the exit code: a program
## compiled for a browser has no exit code to read, and there the
## `[FAILED] <name>` line is what its runner (`src/frontend/tests/
## jsdom-run.mjs`, `chromium-run.mjs`) and the lane count as the failure.

import std/[cmdline, unittest]
when not defined(js) or defined(nodejs):
  # `getProgramResult` / `setProgramResult`; a browser target has neither.
  import std/exitprocs

proc everyTestRan*(): bool =
  ## Whether this process was asked to run every test it declares.
  ##
  ## True for a run with no arguments, and for the tests entry's two
  ## unselected spellings (`--entrypoint=tests` / `--entrypoint=main`, or
  ## `--entrypoint` followed by `tests` / `main`), which run every test.
  ## Any other argument selects tests (`--run-exact=`, `--run=`, a positional
  ## filter), lists them (`--list`, `--entrypoint=list`) or is a program's own
  ## option; the run is then not known to be whole, and the tally does not
  ## apply. A program that calls `disableParamFiltering` and is given
  ## arguments is therefore not checked.
  ##
  ## Where the platform has no command line (`paramCount` raises `OSError` on
  ## the JS backends), `std/unittest` cannot filter either, so every test ran.
  var args: seq[string] = @[]
  try:
    for i in 1 .. paramCount():
      args.add paramStr(i)
  except OSError:
    return true
  case args.len
  of 0:
    true
  of 1:
    args[0] == "--entrypoint=tests" or args[0] == "--entrypoint=main"
  of 2:
    args[0] == "--entrypoint" and (args[1] == "tests" or args[1] == "main")
  else:
    false

type
  TallyWatch* = ref object of OutputFormatter
    ## Notes whether unittest reported a failure while a tally body ran.
    failed: bool

  TallyState* = object
    ## What `beginTally` saved for `endTally`. Not used directly.
    watch: TallyWatch
    earlier: int ## the exit code the tests left, where it is readable

method failureOccurred*(watch: TallyWatch; checkpoints: seq[string];
                        stackTrace: string) =
  watch.failed = true

proc beginTally*(): TallyState =
  ## Start watching unittest's failure reports, and save and clear the exit
  ## code earlier tests set, so the tally body's own outcome can be read
  ## afterwards: a `check` that fails outside a test reports the failure and
  ## sets the exit code to 1, and marks no test. Not called directly;
  ## `whenEveryTestRan` calls it.
  result.watch = TallyWatch()
  addOutputFormatter(result.watch)
  when declared(getProgramResult):
    result.earlier = getProgramResult()
    setProgramResult 0

proc endTally*(name: string; state: TallyState) =
  ## Report the tally body's outcome as a failing test would be reported
  ## (`  [FAILED] <name>`, and exit code 1 where the platform has one), or
  ## restore the exit code the earlier tests left.
  delOutputFormatter(state.watch)
  var failed = state.watch.failed
  when declared(getProgramResult):
    failed = failed or getProgramResult() != 0
  if failed:
    echo "  [FAILED] " & name
    when declared(setProgramResult):
      setProgramResult 1
  else:
    when declared(setProgramResult):
      setProgramResult state.earlier

template whenEveryTestRan*(name: string; body: untyped) =
  ## Run `body`, a whole-program check such as an assertion tally, only when
  ## every test of this program ran (`everyTestRan`). `name` labels the check
  ## in the `[FAILED]` line printed when the body fails.
  if everyTestRan():
    let tallyState = beginTally()
    body
    endTally(name, tallyState)
