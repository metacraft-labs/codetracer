## test_tui_build_prerequisites.nim — CTUI-0.
##
## ## What this asserts, and why it is a test rather than a build step
##
## Three prerequisites stand between a fresh checkout and a TUI that links, and
## every one of them was found by compiling rather than by reading:
##
##   1. `isonim` vendors Facebook Yoga as a git submodule that a fresh
##      workspace does not initialise. Without it the first Nim file that
##      touches layout fails with `cannot find: .../yoga/yoga/YGConfig.cpp`.
##   2. Linking needs a tree-sitter grammar archive. `tree-sitter-nim` does not
##      ship `src/parser.c`; it is generated.
##   3. The link line carries `-ltree-sitter`, whose runtime this repo's dev
##      shell does not put on `LD_LIBRARY_PATH`.
##
## Each of those fails, when it fails, at a point far from its cause: a missing
## submodule surfaces as a missing C++ file several minutes into an unrelated
## compile, and a missing archive surfaces as a linker path nobody recognises.
## This suite exists to move that diagnosis to the front of the run and to name
## the recipe that fixes it.
##
## ## IT DOES NOT SKIP
##
## A missing prerequisite is the defect this file exists to report, so every
## case FAILS on absence. There is no `skip()`, no early `return`, no
## `when false`. A suite that detected a missing prerequisite and returned
## early would be counted PASSED by the lane runner, which is precisely the
## defect catalogued in codetracer-specs/Testing/
## Silent-Self-Pass-Audit-2026-08-23.md — and it would be a particularly
## expensive instance, because the thing it would be silent about is the
## reason every OTHER file in this lane failed.
##
## ## The lane runner runs it first, in every run, so it checks nothing else
##
## `ci/lib/run-nim-test-lane.sh` compiles and runs this file BEFORE any other
## file of the `tui`, `tui-native` and `tui-real-terminal` lanes — the whole
## lane, every `NIM_TEST_LANE_SHARD` shard, every `--file` run — and stops the
## run when it fails, naming `just tui-prereqs`
## (`test_lane_prerequisites_gate` in `ci/lib/test-lane-files.sh`). As one
## file of the `tui` lane it reached one shard only, and no `--file` run: the
## other shards reported a stale grammar archive only as link errors, one per
## suite that reaches the syntax highlighter.
##
## The runner sees this file's verdict, not which case failed, so ANY failed
## case here stops every run of those three lanes. Every case is therefore a
## prerequisite of the link: something without which the lanes' suites cannot
## compile or link, or cannot be checked for it. What CTUI-0 and CTUI-2 assert
## about the build beyond that — the spec's grammar count, grammar submodules
## left clean by generating parsers, the archive at the path `isonim_tui` bakes
## in, the test-only flags the release CLI must refuse, the test-only modules
## its entrypoint must not reach — is `test_tui_build_contract.nim`, an
## ordinary suite of the `tui` lane, whose failure fails that suite and stops
## nothing. A case that is not a link prerequisite belongs there, not here.
##
## Nor can the known-failure ledger (`ci/lib/known-test-failures.tsv`) excuse
## a failure here: the runner counts a registered failure of the gate as a
## failure, because a registration would let the run go on to the link errors
## this file exists to head off.
##
## ## It imports nothing that needs a prerequisite to link
##
## Deliberately: the prerequisites this file checks are what a compile of the
## product code NEEDS. A suite that imported `isonim_tui` to report a missing
## grammar archive could not link without the archive it was written to report.
## So it is the one file in the lane that still runs when everything else
## cannot.
##
## Its whole import closure is the standard library, `common/assertion_tally`,
## `support/tui_build_inputs` and the `test_support/state_isolation` every
## suite here is compiled with, and those three import the standard library
## only. No product module, and nothing from a sibling checkout: a missing
## grammar archive, tree-sitter runtime or Yoga submodule — or a missing
## isonim, which the Yoga case then reports by path — leaves this file
## compiling and linking. An import added here must keep it so.

# `std/times` is here for the `<` on `Time` that the freshness comparison
# needs; `std/os` returns `Time` values but does not export the comparison.
# `support/tui_build_inputs` runs git for the one question only git can
# answer here: which `parser.c` a grammar submodule COMMITS.
import std/[os, strutils, times, unittest]
import ../../../common/assertion_tally
import ./support/tui_build_inputs

# Read off a run, as codetracer-specs/Testing/Verification-Harness-Traps.md §4c
# asks: the count is asserted at the end, so a case that returned early or a
# loop that skipped a member reddens the file on the spot rather than being
# noticed by someone differencing two runs. Declared on ONE line because
# `ci/lib/run-nim-test-lane.sh` reads exactly that spelling — inside a `const`
# block it is invisible to the lane and the file reports "declared none".
const ExpectedAssertions = 15

var countedAssertions = 0

template ck(condition: untyped) =
  ## `check`, counted.
  inc countedAssertions
  check condition

proc commitsParserC(root: string; grammar: string): bool =
  ## Does this grammar COMMIT `src/parser.c`, or must it be generated?
  ##
  ## Asked of git, mirroring `grammar_commits_parser_c` in
  ## `scripts/build-tui-grammars.sh`. `fileExists` would answer yes for a
  ## leftover from the era when that script generated in place, and this suite
  ## would then compare the archive's freshness against a file nothing compiles.
  ## The two must agree, so they ask the same question the same way.
  git(root / grammar, "ls-files", "--error-unmatch", "src/parser.c").code == 0

proc generatedDir(root: string; grammar: string): string =
  ## Where `tree-sitter generate -o` puts a grammar that ships no parser.c.
  ##
  ## OUTSIDE THE SUBMODULE, which is the point: the in-place form overwrites
  ## `src/tree_sitter/parser.h`, which is TRACKED, with whichever copy the
  ## tree-sitter CLI on PATH carries — and a build step that dirties a
  ## submodule blocks every push from the checkout that ran it, because the
  ## workspace pre-push gate refuses uncommitted changes in a repo's
  ## develop-set closure. `test_tui_build_contract.nim` asserts that the
  ## submodules were left clean.
  root / "build" / "grammars" / "generated" /
    grammar[len("libs/") .. ^1]

proc parserCPath(root: string; grammar: string): string =
  ## The `parser.c` the archive is actually built from, wherever it lives.
  if commitsParserC(root, grammar):
    root / grammar / "src" / "parser.c"
  else:
    generatedDir(root, grammar) / "parser.c"

proc grammarSources(root: string; grammar: string): seq[string] =
  ## The translation units the archive is built from, for one grammar.
  result = @[]
  let parser = parserCPath(root, grammar)
  if fileExists(parser):
    result.add(parser)
  for unit in ["scanner.c", "scanner.cc"]:
    let p = root / grammar / "src" / unit
    if fileExists(p):
      result.add(p)

suite "CTUI-0: TUI build prerequisites":

  let root = repoRoot()
  let grammars = declaredGrammars(root)
  let archive = grammarArchive(root)

  test "the declared grammar set is non-empty":
    # THE NON-VACUITY FLOOR, and it is the check rather than a formality.
    # Every assertion below this one is quantified over `grammars`; on an empty
    # sequence they all pass, and the suite would report a clean sweep of a set
    # it never read (Verification-Harness-Traps §4, §6a). How many grammars
    # there should be is not a link prerequisite: `test_tui_build_contract.nim`
    # holds the set to the spec's count.
    checkpoint("declared grammars: " & $grammars.len & " — " & grammars.join(", "))
    ck grammars.len > 0

  test "every declared grammar submodule is checked out":
    var populated = 0
    for g in grammars:
      let hasParser = fileExists(root / g / "src" / "parser.c")
      let hasGrammar = fileExists(root / g / "src" / "grammar.json")
      if hasParser or hasGrammar:
        inc populated
      else:
        checkpoint("grammar submodule not checked out: " & g &
                   " — run `" & PrereqRecipe & "`")
    ck populated == grammars.len

  test "tree-sitter-nim's parser.c was generated, outside the submodule":
    # The one grammar whose parser.c is NOT committed: tree-sitter-nim
    # gitignores it and produces it from the grammar. `just tui-prereqs` runs
    # `tree-sitter generate -o <scratch> src/grammar.json` — the JSON form,
    # because the bare `tree-sitter generate` loads grammar.js through node and
    # fails on a host without one; and `-o`, because the in-place form
    # overwrites `src/tree_sitter/parser.h`, which the submodule TRACKS.
    # `test_tui_build_contract.nim` asserts the consequence; this one asserts
    # the location.
    let gen = generatedDir(root, "libs/tree-sitter-nim")
    let parser = gen / "parser.c"
    if not fileExists(parser):
      checkpoint("missing " & parser & " — run `" & PrereqRecipe & "`")
    ck fileExists(parser)
    if fileExists(parser):
      # A zero-byte or truncated file would satisfy `fileExists` and fail at
      # `ar` time with a message about an object rather than about a grammar.
      ck getFileSize(parser) > 1_000_000
    # The runtime header the SAME generate run emitted. `parser.c` includes
    # `tree_sitter/parser.h`, and compiling it against the submodule's pinned
    # copy instead is an ABI mismatch found at compile time or not at all —
    # which is the reason the scratch directory holds both.
    if not fileExists(gen / "tree_sitter" / "parser.h"):
      checkpoint("missing " & gen / "tree_sitter" / "parser.h" &
                 " — run `" & PrereqRecipe & "`")
    ck fileExists(gen / "tree_sitter" / "parser.h")

  test "isonim's Yoga submodule is populated":
    # `isonim/src/isonim/layout/yoga` is a git submodule; an uninitialised one
    # is an empty directory, so `dirExists` is not evidence. YGConfig.cpp is
    # the file the compiler names when it is absent, which makes it the honest
    # thing to look for.
    let yoga = root.parentDir / "isonim" / "src" / "isonim" / "layout" / "yoga"
    if not fileExists(yoga / "yoga" / "YGConfig.cpp"):
      checkpoint("isonim's Yoga submodule is not populated at " & yoga &
                 " — run `" & PrereqRecipe & "`")
    ck fileExists(yoga / "yoga" / "YGConfig.cpp")

  test "the grammar archive exists and is newer than every grammar source":
    if not fileExists(archive):
      checkpoint("missing " & archive & " — run `" & PrereqRecipe & "`")
    ck fileExists(archive)
    if fileExists(archive):
      let archiveTime = getLastModificationTime(archive)
      var stale: seq[string] = @[]
      var inspected = 0
      for g in grammars:
        for src in grammarSources(root, g):
          inc inspected
          if getLastModificationTime(src) > archiveTime:
            stale.add(src)
      # The count control again: `stale.len == 0` is satisfied by a loop that
      # inspected nothing, and a `grammarSources` that stopped resolving would
      # produce exactly that.
      checkpoint("grammar sources inspected: " & $inspected)
      ck inspected >= grammars.len
      if stale.len > 0:
        checkpoint("grammar sources newer than the archive: " & stale.join(", ") &
                   " — run `" & PrereqRecipe & "`")
      ck stale.len == 0

  test "the archive carries one member per declared grammar":
    # This is the assertion that distinguishes "a file exists" from "the
    # archive contains the grammars". A truncated archive, an `ar` invocation
    # that lost its argument list, or a loop that skipped a grammar all leave a
    # file behind, and only this notices.
    ck fileExists(archive)
    if fileExists(archive):
      let (found, missing) = countGrammarMembers(archive, grammars)
      for member in missing:
        # NOT `PrereqRecipe & " --force"`: `just` reads a trailing word as a
        # second recipe name and answers `Justfile does not contain recipe
        # '--force'`. The forcing flag belongs to the script, which
        # `tui-prereqs` calls without arguments.
        checkpoint("archive has no member " & member &
                   " — run `bash scripts/build-tui-grammars.sh --force`")
      checkpoint("archive members matched: " & $found & "/" & $grammars.len)
      ck found == grammars.len

  test "the tree-sitter runtime was resolved and recorded":
    # `-ltree-sitter` is on the link line whether or not this host has the
    # runtime, so its absence is a link failure with no context. `just
    # tui-prereqs` resolves it and writes the flags down; this asserts the
    # record exists AND still points at a directory that holds the library, so
    # a garbage-collected nix store path is caught here rather than at link
    # time.
    let flagsFile = root / "build" / "grammars" / "tui-link-flags.txt"
    if not fileExists(flagsFile):
      checkpoint("missing " & flagsFile & " — run `" & PrereqRecipe & "`")
    ck fileExists(flagsFile)
    if fileExists(flagsFile):
      let flags = readFile(flagsFile).strip()
      checkpoint("recorded link flags: " & flags)
      ck flags.startsWith("-L")
      ck flags.contains("-Wl,-rpath,")
      var libDir = flags.split(' ')[0]
      libDir = libDir[2 .. ^1]
      var haveRuntime = false
      for name in ["libtree-sitter.so", "libtree-sitter.dylib",
                   "libtree-sitter.a"]:
        if fileExists(libDir / name) or symlinkExists(libDir / name):
          haveRuntime = true
      if not haveRuntime:
        checkpoint("no libtree-sitter in " & libDir &
                   " — run `" & PrereqRecipe & "`")
      ck haveRuntime

  whenEveryTestRan "assertion count":
    # Printed as well as asserted: `ci/lib/run-nim-test-lane.sh` reads a
    # `CHECKS: <n>` line as a RUNTIME assertion count, which is strictly
    # better evidence than the `[OK]` markers it otherwise has to tally —
    # unittest prints one of those per test block, including a block that
    # asserted nothing.
    echo "CHECKS: " & $countedAssertions
    checkpoint("counted assertions: " & $countedAssertions)
    check countedAssertions == ExpectedAssertions
