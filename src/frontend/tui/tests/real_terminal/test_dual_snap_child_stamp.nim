## test_dual_snap_child_stamp.nim — Tier 2's child-app rebuild stamp covers the
## `isonim-tui` checkout the child links.
##
## ## The defect this pins
##
## `dual_snap.compileChildApp` reuses `test-logs/tui-dual-snap/bin/<stem>` when
## the binary is newer than its stamp. The stamp was a hand-written list of
## in-repo trees — `app/`, `host/` and a few others — that left out the
## `isonim-tui` checkout whose renderer every child links, the other sibling
## libraries, and most of the in-repo modules a child imports. CTF-P1b's SGR 58 work landed in
## `isonim-tui`'s `text/ansi`, the Agent Harbor story host built before it was
## reused, and the Tier-2 terminal ran the OLD renderer against a Tier-1 model
## built with the NEW one: the coverage suite went red on a correct tree and
## stayed red until someone deleted the binary by hand. Run the other way, the
## same stale child keeps passing after an `isonim-tui` regression.
##
## ## How it is recreated
##
## The suite copies the `isonim-tui` source tree the child would link, points
## `ISONIM_TUI_SRC` at the copy (the override `config.nims` gives the child
## compile), builds `tests/apps/app_stamp_probe.nim` through `compileChildApp`,
## then EDITS one encoder in the copy — the same module the SGR 58 change
## touched — and asks `compileChildApp` for the child again. The probe prints
## that encoder's bytes, so what is asserted is what the binary RUNS, not what
## the stamp decided:
##
##   1. after the edit, the child prints the edited bytes (the defect: it
##      printed the old ones, because nothing in the stamp had changed);
##   2. asked again with nothing changed, the binary is reused, not relinked —
##      the stamp must cost one rebuild per edit, not one per case;
##   3. touching a module no hand-written list named — `common/key_names` in
##      this repository, `nim_everywhere/platform` in a sibling — rebuilds the
##      child, because the stamp is now the set of files the compile read; so
##      does touching a file the child embeds with `staticRead` from another
##      directory, which the compiler does not report, and touching the
##      directory of a module it read, which is how adding or deleting a file
##      there shows;
##   4. a stamp marked `volatile` — a module read something the stamp cannot
##      name — is never trusted;
##   5. pointed back at the workspace's own `isonim-tui`, whose files are all
##      OLDER than the binary, the child is rebuilt and prints the original
##      bytes. Modification times alone cannot see a change of checkout.
##
## Cases 1 and 5 also read which tree the compiler REPORTED reading the
## encoder from (the stamp's `source` lines): the copy, then the workspace's
## tree. That is what the child links, asked of the compiler rather than of
## the stamp's own resolution, which predicts it.
##
## ## In the checkout `just build-once` leaves
##
## `just build-once` writes a `repro.paths` at the checkout's root naming the
## workspace's nim-everywhere and isonim-tui, and the `tui-real-terminal`
## lane runs after it. This suite once refused to run in
## such a checkout, and case 5 failed there with it: `config.nims` puts those
## two directories on the search path before it reads the file, and Nim does
## not move a directory it already has, so the compiler kept linking
## `ISONIM_TUI_SRC`, while the stamp read the file as outranking the override.
## The stamp named the workspace's isonim-tui in every case, so pointing back
## at it changed nothing the stamp could see, and the stale child was reused.
##
## So every case runs in that checkout: when the root has no `repro.paths`,
## the suite writes the one `build-once` writes, marked as its own, and
## removes it when it ends. A `repro.paths` the suite did not write is the
## checkout's and is left as it is; the copy is still the isonim-tui the child
## links, because `config.nims` adds `ISONIM_TUI_SRC` after the paths files,
## and the sibling trees the suite reads and touches are the ones the child
## resolves (`resolvedLibrarySource`), whichever checkout the files name.
##
## The suite uses `compileChildApp`, `appBinaryPath`, `repoRoot` and
## `resolvedLibrarySource`, which predate both fixes, so it compiles against
## an unfixed `dual_snap.nim`. Against the first (a stamp that was a list of
## trees) it fails at every case by name (2 because case 1 never rebuilt the
## child, 4 because that code writes no stamp to mark); against the second
## (the precedence the resolver read into the paths files) it fails the
## preconditions and case 5.
## The stamp's own parsers are held to their inputs in
## `test_dual_snap_stamp_parsers.nim`.
##
## ## NO MOCKS, AND NONE IS JUSTIFIED
##
## The child is compiled by the product's own compile line from a real copy of
## the real `isonim-tui` tree, and run as a real process. The one thing the
## suite changes is the process environment the compile inherits, which is the
## documented override and not a substitution inside the subject.
##
## Case 3 cannot use a copy: nothing it touches has an override to point at
## one. It moves the REAL files' modification times forward and puts each back
## afterwards, even when a check fails, unless something else changed it in
## between; their contents are never written.
##
## The `repro.paths` the suite writes is the file `just build-once` writes,
## and it names directories `config.nims` already puts on the search path, so
## no compile in the checkout resolves a module differently while it exists.
##
## ## Templates, not procs, for anything that calls `check`
##
## `std/unittest`'s `check` assigns `testStatusIMPL`, which the `test` template
## injects into its own scope; inside a `proc` that symbol is invisible.

import std/[os, osproc, strutils, times, unittest]
import ../../../../common/assertion_tally

import ../../testing/dual_snap

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads exactly this
# spelling as a RUNTIME assertion count, and inside a `const` block the
# declaration is invisible to it.
const ExpectedAssertions = 29

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  Stem = "app_stamp_probe"
  EncoderModule = "isonim_tui" / "text" / "ansi.nim"
  OriginalLine = "proc cursorHide*(): string {.inline.} = \"\\x1b[?25l\""
    ## The line the suite edits in its copy. Matched literally so an upstream
    ## rewrite of it fails the suite by name instead of editing nothing.
  EditedLine = "proc cursorHide*(): string {.inline.} = \"\\x1b[?25lSTAMP\""
  OriginalOutput = "CURSOR-HIDE \"\\x1B[?25l\""
  EditedOutput = "CURSOR-HIDE \"\\x1B[?25lSTAMP\""
  NimEverywhereModule = "nim_everywhere" / "platform.nim"
  IsonimTuiEntry = "isonim_tui.nim"
  NimEverywhereEntry = "nim_everywhere.nim"
  OwnReproPathsMarker =
    "# Written by test_dual_snap_child_stamp.nim, which removes it at its end."
    ## The first line of a `repro.paths` this suite wrote. A file without it
    ## is the checkout's own and is never written or removed.

# THE CHECKOUT `just build-once` LEAVES (see the header): its `repro.paths`,
# written here when the checkout has none, or kept from a run of this suite
# that was killed before it could remove its own.
let reproPaths = repoRoot() / "repro.paths"
let ownsReproPaths = not fileExists(reproPaths) or
                     readFile(reproPaths).startsWith(OwnReproPathsMarker)
if ownsReproPaths:
  var text = OwnReproPathsMarker & "\n"
  for sibling in ["nim-everywhere", "isonim-tui"]:
    text.add "switch(\"path\", \"" & repoRoot().parentDir / sibling / "src" &
             "\")\n"
  writeFile(reproPaths, text)

proc runProbe(): string =
  let (output, code) = execCmdEx(appBinaryPath(Stem).quoteShell)
  if code != 0:
    raise newException(OSError,
      "app_stamp_probe exited " & $code & ":\n" & output)
  output.strip()

proc binTime(): Time =
  getLastModificationTime(appBinaryPath(Stem))

proc linksEncoderFrom(tree: string): bool =
  ## Whether the compile that built the child REPORTED reading the encoder's
  ## directory from the isonim-tui `src/` tree `tree`: the stamp records the
  ## directory of every module the compiler named (`source <dir>`), in the
  ## canonical form the compiler prints.
  let encoderDir = expandFilename(tree) / EncoderModule.parentDir
  for line in readFile(appBinaryPath(Stem) & ".stamp").splitLines():
    if line == "source " & encoderDir:
      return true
  false

# The isonim-tui the child links with no `ISONIM_TUI_SRC` (the tree the suite
# copies, and the one case 5 points back at), and the nim-everywhere it links
# (the one case 3 touches): resolved as the child compile resolves them, so
# a paths file that names other checkouts of them moves both.
let workspaceTui = resolvedLibrarySource("isonim-tui", IsonimTuiEntry, "")
let keyNames = repoRoot() / "src" / "common" / "key_names.nim"
let nimEverywhere =
  resolvedLibrarySource("nim-everywhere", NimEverywhereEntry, "") /
  NimEverywhereModule
let eventsSource = repoRoot() / "src" / "common" / "common_types" /
                   "codetracer_features" / "events.nim"

template rebuildsAfterTouching(path: string) =
  ## Moves `path`'s modification time to now, asks for the child, and puts
  ## the time back whatever happens.
  let before = binTime()
  let original = getLastModificationTime(path)
  var touched = getTime()
  try:
    setLastModificationTime(path, touched)
    # Read back: the file system keeps less precision than `getTime` has.
    touched = getLastModificationTime(path)
    compileChildApp(Stem)
    checkpoint("touched " & path & "; binary " & $before & " -> " & $binTime())
    ck binTime() != before
    ck runProbe() == EditedOutput
  finally:
    # Put back only our own touch: a real edit made meanwhile keeps its time.
    if getLastModificationTime(path) == touched:
      setLastModificationTime(path, original)
let copyRoot = getTempDir() / ("ct-dual-snap-stamp-" & $getCurrentProcessId())
let copyTui = copyRoot / "src"

# THE CASES BELOW ARE ONE SEQUENCE: each starts from the copy, the child and
# the stamp the case before it left. `ct test` runs each case alone, in its
# own process, so a case that did not run right after its predecessor first
# rebuilds that starting point (`arrangeCopy`, `arrangeEditedChild`). Nothing
# there is counted: in a run of every case it never runs.
var lastCase = 0

proc arrangeCopy() =
  ## What the first case leaves: no child, and `ISONIM_TUI_SRC` naming a fresh
  ## copy of the workspace's isonim-tui.
  removeFile(appBinaryPath(Stem))
  removeFile(appBinaryPath(Stem) & ".stamp")
  removeDir(copyRoot)
  copyDir(workspaceTui, copyTui)
  putEnv("ISONIM_TUI_SRC", copyTui)

proc arrangeEditedChild() =
  ## What the second case leaves: the copy's encoder edited, and the child
  ## built from it.
  arrangeCopy()
  let module = copyTui / EncoderModule
  writeFile(module, readFile(module).replace(OriginalLine, EditedLine))
  compileChildApp(Stem)

suite "dual-snap child stamp covers the isonim-tui checkout":
  test "the suite's preconditions hold":
    # A stale probe from an earlier run would let case 1 pass on a binary this
    # run never built, so the run starts with none.
    removeFile(appBinaryPath(Stem))
    removeFile(appBinaryPath(Stem) & ".stamp")
    ck fileExists(workspaceTui / EncoderModule)
    ck fileExists(keyNames)
    ck fileExists(nimEverywhere)
    ck fileExists(eventsSource)
    ck OriginalLine in readFile(workspaceTui / EncoderModule)
    removeDir(copyRoot)
    copyDir(workspaceTui, copyTui)
    putEnv("ISONIM_TUI_SRC", copyTui)
    # With the checkout's `repro.paths` naming the workspace's isonim-tui, the
    # stamp still resolves the copy: `config.nims` adds `ISONIM_TUI_SRC` after
    # the paths files, and an entry that repeats a directory already on the
    # search path moves nothing. Resolving the workspace's tree here instead
    # is what left case 5's switch back to it unseen.
    ck resolvedLibrarySource("isonim-tui", IsonimTuiEntry, "ISONIM_TUI_SRC") ==
       copyTui
    lastCase = 1

  test "an isonim-tui edit rebuilds the child, which runs the edited renderer":
    if lastCase != 1:
      arrangeCopy()
    compileChildApp(Stem)
    ck runProbe() == OriginalOutput
    # The compiler read the encoder from the copy, the tree the suite edits.
    ck linksEncoderFrom(copyTui)
    ck not linksEncoderFrom(workspaceTui)
    let before = binTime()
    let module = copyTui / EncoderModule
    writeFile(module, readFile(module).replace(OriginalLine, EditedLine))
    ck EditedLine in readFile(module)
    compileChildApp(Stem)
    checkpoint("binary " & $before & " -> " & $binTime())
    ck binTime() != before
    ck runProbe() == EditedOutput
    lastCase = 2

  test "an unchanged tree reuses the child instead of relinking it":
    if lastCase != 2:
      arrangeEditedChild()
    let before = binTime()
    compileChildApp(Stem)
    ck binTime() == before
    ck runProbe() == EditedOutput
    lastCase = 3

  test "touching a module no hand-written list named rebuilds the child":
    if lastCase != 3:
      arrangeEditedChild()
    rebuildsAfterTouching(keyNames)
    rebuildsAfterTouching(nimEverywhere)
    rebuildsAfterTouching(eventsSource)
    rebuildsAfterTouching(keyNames.parentDir)
    # And once more with nothing touched, it is reused again.
    let before = binTime()
    compileChildApp(Stem)
    ck binTime() == before
    lastCase = 4

  test "a stamp marked volatile is never trusted":
    if lastCase != 4:
      arrangeEditedChild()
    let stamp = appBinaryPath(Stem) & ".stamp"
    writeFile(stamp, readFile(stamp) & "volatile " & keyNames & "\n")
    let before = binTime()
    compileChildApp(Stem)
    ck binTime() != before
    ck "volatile " notin readFile(stamp)
    lastCase = 5

  test "pointing back at the workspace's isonim-tui rebuilds the child":
    if lastCase != 5:
      arrangeEditedChild()
    let before = binTime()
    delEnv("ISONIM_TUI_SRC")
    compileChildApp(Stem)
    ck binTime() != before
    ck runProbe() == OriginalOutput
    # And the compiler read it from the workspace's tree, not the copy.
    ck linksEncoderFrom(workspaceTui)
    ck not linksEncoderFrom(copyTui)
    lastCase = 6

  # The copy is removed here rather than at the end of the case that last
  # uses it, so a failing case does not leave it in the temp directory; the
  # suite's own `repro.paths` likewise, unless something replaced it.
  removeDir(copyRoot)
  if ownsReproPaths and fileExists(reproPaths) and
     readFile(reproPaths).startsWith(OwnReproPathsMarker):
    removeFile(reproPaths)
  whenEveryTestRan "every assertion in this file ran":
    echo "CHECKS: " & $countedAssertions
    checkpoint("counted assertions: " & $countedAssertions)
    check countedAssertions == ExpectedAssertions
