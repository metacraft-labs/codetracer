## oracle_closure.nim — what a sentinel oracle can REACH, asked of the shared
## import extractor at compile time.
##
## NOT-A-TEST-LANE-FILE: compile-time helpers shared by the three law suites
## whose oracles must be independent of the editor model —
## `../unit/test_editor_decoration_laws.nim` (LAW-D1),
## `../unit/test_editor_async_laws.nim` (LAW-V5) and
## `../unit/test_editor_history_laws.nim` (LAW-H1). The assertions are there.
##
## =========================================================================
## WHY A CLOSURE, AND WHY THE BODY SCAN IS NOT ENOUGH
## =========================================================================
##
## Each of those suites scans its oracle's own text for the spellings a second
## copy of the model would need. That scan reads one stretch of source, so a
## helper defined beside the oracle under a name the forbidden list does not
## hold, and called from it, reaches the model with the scan green. Measured:
## a `siteFrom` that called `reconcile`, called from LAW-V5's `oracleSite`,
## left every case of the async suite green while the oracle sat in a module
## importing `change_set` and `reconcile`.
##
## What an oracle can CALL is bounded by what its module can IMPORT. So each
## suite asks `ci/test/oracle-import-closure.sh` — a walk over
## `ci/lib/nim-imports.sh`, the extractor every import gate in this repository
## shares — whether the transitive closure of the module that defines its
## oracle holds any module of the editor model, and asserts that it does not.
## Each suite also asks the same question of its own generator, whose closure
## DOES reach the model, and asserts the gate says so: a gate that passed every
## module would otherwise satisfy the first assertion.
##
## =========================================================================
## THE SUBJECT IS READ OFF THE ORACLE, NOT WRITTEN DOWN
## =========================================================================
##
## `moduleDefining(oracleSite)` is the file the compiler found `oracleSite` in.
## A path written into the suite would go on naming the oracle's old home after
## somebody moved it back into the generator, and the check would go on passing
## over a module the law no longer calls. Read off the symbol, the check
## follows the oracle the law actually uses, wherever it is.
##
## =========================================================================
## WHY AT COMPILE TIME
## =========================================================================
##
## The three suites run on the native, JS and wasm lanes, and `nim js` has no
## way to start a process at run time. `gorgeEx` runs in the compiler, on the
## host, for every backend — so the gate runs once per compile, on every lane
## that compiles the suite, and its verdict is a constant the suite asserts at
## run time like any other. A failure to run the gate at all (no `bash`, a
## moved script) is a non-zero exit code and an empty verdict, which fails the
## assertions rather than skipping them. There is no cache: `gorgeEx` with an
## empty cache key reruns the command on every compile, which is what a
## mutation harness that edits an oracle and recompiles relies on.

import std/[macros, os]

type GateRun* = tuple[output: string, exitCode: int]
  ## What `gorgeEx` returns: the command's combined output and exit status.

const RepoRoot* = currentSourcePath().parentDir.parentDir.parentDir.parentDir
  .parentDir.parentDir
  ## `src/frontend/viewmodel/tests/generators/<this file>` — six hops.

const ClosureGate* = RepoRoot / "ci/test/oracle-import-closure.sh"
  ## The gate. Its header says what it checks and why each check exists.

const ClosureGateContract* = RepoRoot / "ci/test/oracle-import-closure-test.sh"
  ## The gate's contract suite: one synthetic tree per route past a text scan,
  ## and a clean control.

const ModelDir* = RepoRoot / "src/frontend/viewmodel/editor"
  ## The directory the gate denies by default. Named here so a suite can
  ## compare it with its own enumeration of the same directory.

macro moduleDefining*(routine: typed): string =
  ## The file that DEFINES `routine`, as the compiler resolved it.
  ##
  ## Refuses an overloaded name rather than picking one: two definitions could
  ## live in two modules, and the closure of the wrong one is not evidence
  ## about the oracle a law calls.
  if routine.kind != nnkSym:
    error("moduleDefining: `" & routine.repr & "` must name exactly one " &
          "routine; an overloaded or non-routine name has no single module",
          routine)
  let impl = routine.getImpl
  if impl.kind notin RoutineNodes:
    error("moduleDefining: `" & routine.repr & "` is not a routine", routine)
  result = newLit(impl.lineInfoObj.filename)

proc shellArg(s: string): string {.compileTime.} =
  ## POSIX quoting, because the command is always run by `bash` — including on
  ## a JS compile, where `quoteShell` is not defined.
  quoteShellPosix(s)

proc runClosureGate*(module: string): GateRun {.compileTime.} =
  ## The gate over one module, run now, in the compiler.
  gorgeEx("bash " & shellArg(ClosureGate) & " " & shellArg(module))

proc runClosureGateContract*(): GateRun {.compileTime.} =
  ## The gate's contract suite, run now, in the compiler.
  gorgeEx("bash " & shellArg(ClosureGateContract))
