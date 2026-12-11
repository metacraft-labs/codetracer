## project_trust_store_test.nim — the filesystem half of the project trust
## grant (`launch/project_trust_store.nim`), against a real ledger: where the
## ledger lives when there is no user root, what a read and a write that fail
## report, what a revocation records as its note, and what upkeep may forget.
##
## ## WHAT IS REAL HERE
##
## Every checkout is a real directory under `getTempDir()`, identified by the
## module's own `checkoutIdentity`. Every decision goes through
## `grantExecutableTier`, `revokeExecutableTier` or `updateProjectTrustAt` into
## a real `projects.tsv` under a scratch user root, and every assertion about
## what was recorded reads that file back with `loadProjectTrust`. Nothing
## stands in for the filesystem, the lock or the ledger.
##
## ## THE FAILURE FIXTURES HOLD FOR EVERY USER, ROOT INCLUDED
##
## This lane may run as root, and root ignores file modes. So an UNREADABLE
## ledger is a symlink to `/proc/self/mem` on Linux — a regular file to
## `stat`, whose read from offset 0 fails with EIO for every user because no
## process maps its lowest page — and an UNWRITABLE ledger lives under a
## regular FILE where its directory has to be. Each fixture is proved before
## it is used, so no case passes because its setup quietly failed.
##
## ## THE ENVIRONMENT IS SAVED AND RESTORED
##
## Each case points `CODETRACER_USER_ROOT` at its own scratch directory; the
## case about having no user root also unsets `HOME` and `CODETRACER_HOME`
## and runs from the scratch directory. `teardown` puts the three variables
## and the working directory back, so no later case inherits a deleted root.
##
## Every assertion helper is a `template`: a `check` inside a plain `proc`
## reports the failed comparison and then `[OK]`.
##
## Compile and run (lane `ct-cli-units`):
##   nim c -r --mm:refc src/ct/launch/project_trust_store_test.nim

import std/[os, strutils, unittest]
import ../../common/assertion_tally

import ../../common/project_definitions
import ./grant_store
import ./project_trust_store

const ExpectedAssertions = 42
  ## Written from a run, and asserted against the tally at the end of the file.
  ## Off POSIX no directory name can carry a newline, so the revocation-note
  ## case has nothing to build there and counts its ten assertions instead.

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

template ckEq(a, b: untyped) =
  inc countedAssertions
  check a == b

const
  At = "2026-12-11T00:00:00Z"
  EnvNames = [userRootEnvVar, "HOME", "CODETRACER_HOME"]
    ## Every variable a user root is resolved from: `CODETRACER_USER_ROOT`,
    ## then `$CODETRACER_HOME/launcher`, then `$HOME/.codetracer`
    ## (`grant_store.launcherUserRoot`).
  NoSuchRow = "(no such row was recorded)"
    ## What `noteOf` answers for a row that is not there. It is neither a path
    ## nor `UnrepresentablePathNote`, so it equals no note a case expects.

proc snapshotEnv(): seq[(string, string, bool)] =
  for n in EnvNames: result.add (n, getEnv(n, ""), existsEnv(n))

proc restoreEnv(saved: seq[(string, string, bool)]) =
  for (n, v, present) in saved:
    if present: putEnv(n, v)
    else: delEnv(n)

proc noteOf(ledger: ProjectTrustLedger; identity: RepositoryIdentity;
            kind: DefinitionFileKind; decision: TrustDecision): string =
  ## The note on the last row recording `decision` about `identity`'s `kind`,
  ## or `NoSuchRow`. A query, not an assertion helper: a case that looks for a
  ## row that was never written fails its comparison instead of raising.
  result = NoSuchRow
  for e in ledger.entries:
    if e.identity == identity and e.kind == kind and e.decision == decision:
      result = e.note

proc firstProblem(parse: TrustLedgerParse): string =
  ## The first problem a load reported, or "" when it reported none.
  if parse.problems.len > 0: parse.problems[0] else: ""

proc deviceAndInode(identity: RepositoryIdentity): string =
  ## `<device>:<inode>` of an `fs1:` / `fs2:` identity, or "". Used only to
  ## prove the upkeep fixture: two live directories differ in it.
  let parts = identity.split(':')
  if parts.len >= 3: parts[1] & ":" & parts[2] else: ""

var scratchCounter = 0

suite "the project trust ledger on disk":

  setup:
    let saved = snapshotEnv()
    let cwd = getCurrentDir()
    inc scratchCounter
    let tmp = getTempDir() / ("ct-project-trust-store-" &
                              $getCurrentProcessId() & "-" & $scratchCounter)
    removeDir(tmp)
    createDir(tmp)
    let userRoot = tmp / "user-root"
    putEnv(userRootEnvVar, userRoot)

  teardown:
    setCurrentDir(cwd)
    restoreEnv(saved)
    removeDir(tmp)

  test "with no user root there is no ledger path, and nothing is read or recorded in the working directory":
    # `projectTrustLedgerPath` promises the ledger's ABSOLUTE path, or "" when
    # there is no user root. A relative `projects.tsv` instead would read and
    # record trust decisions in whatever directory the process runs in.
    for n in EnvNames: delEnv(n)
    # Run from the scratch directory, so a path that wrongly falls back to the
    # working directory lands where this case looks and teardown cleans up.
    setCurrentDir(tmp)
    let checkout = tmp / "checkout"
    createDir(checkout)
    ckEq launcherUserRoot(), ""
    ckEq projectTrustLedgerPath(), ""
    # "Nowhere to read from" is a problem the caller is told, not an empty
    # ledger that reads as "nothing is trusted".
    ck firstProblem(loadProjectTrust()).contains("no user root")
    ck checkoutIdentity(checkout).len > 0
    # Both decisions are refused with the reason, rather than recorded
    # somewhere the next start will not look.
    ck grantExecutableTier("", checkout, dfkVisualiserCode,
                           contentDigest("module bytes"), At).contains(
                             "no user root")
    ck revokeExecutableTier("", checkout, dfkVisualiserCode, At).contains(
      "no user root")
    var present: seq[string] = @[]
    for entry in walkDir(tmp, relative = true): present.add entry.path
    ckEq present, @["checkout"]

  test "a ledger that exists but cannot be read is a problem, not an empty ledger":
    # The load's promise: "nothing is trusted" and "I could not read what is
    # trusted" are distinguishable. An ABSENT ledger is the first — the
    # ordinary first run — so it is empty and reports nothing.
    let absent = loadProjectTrust(userRoot)
    ck absent.problems.len == 0 and absent.ledger.entries.len == 0
    let ledger = projectTrustLedgerPath(userRoot)
    createDir(ledger.parentDir)
    when defined(linux):
      createSymlink("/proc/self/mem", ledger)
    else:
      writeFile(ledger, TrustLedgerHeader & "\n")
      setFilePermissions(ledger, {})
    # THE FIXTURE IS PROVED: the ledger is there as a file, and an ordinary
    # read of it fails.
    ck fileExists(ledger)
    var readFailed = false
    try:
      discard readFile(ledger)
    except CatchableError:
      readFailed = true
    ck readFailed
    let parse = loadProjectTrust(userRoot)
    ckEq parse.problems.len, 1
    ck firstProblem(parse).startsWith(
      "could not read the project trust ledger at '" & ledger & "'")
    ckEq parse.ledger.entries.len, 0

  test "a decision that cannot be written is reported, never answered as success":
    # "" means the decision asked for is the one in force. A revocation that
    # never reached the disk and was answered "" is code the user stopped that
    # runs again at the next start.
    #
    # The user root is a regular FILE, so the ledger's directory would have to
    # be created under a file: that fails for every user, root included.
    let blocked = tmp / "user-root-is-a-file"
    writeFile(blocked, "not a directory\n")
    let ledger = projectTrustLedgerPath(blocked)
    var mkdirFailed = false
    try:
      createDir(ledger.parentDir)
    except CatchableError:
      mkdirFailed = true
    ck mkdirFailed
    let checkout = tmp / "checkout"
    createDir(checkout)
    let id = checkoutIdentity(checkout)
    ck id.len > 0
    let direct = updateProjectTrustAt(ledger, proc(l: var ProjectTrustLedger) =
      discard l.grant(id, dfkVisualiserCode, contentDigest("v1"), At, checkout))
    ck direct.startsWith(
      "could not write the project trust ledger at '" & ledger & "'")
    ck grantExecutableTier(blocked, checkout, dfkVisualiserCode,
                           contentDigest("v1"), At).startsWith(
                             "could not write the project trust ledger")
    ck revokeExecutableTier(blocked, checkout, dfkVisualiserCode, At).startsWith(
      "could not write the project trust ledger")
    ckEq loadProjectTrust(blocked).ledger.stateOf(id, dfkVisualiserCode),
         tsUndecided

  test "a revocation is annotated as the grant is: the checkout path, or a placeholder when no row can carry it":
    # Both entry points default the note through ONE function,
    # `pathAnnotation`, so the grant and the revocation cannot disagree about
    # what a path may say. A path carrying a newline costs its annotation and
    # never the decision — and a revocation the ledger refused would leave the
    # code running.
    when defined(posix):
      let plain = tmp / "plain-checkout"
      createDir(plain)
      let plainId = checkoutIdentity(plain)
      ck plainId.len > 0
      ckEq revokeExecutableTier(userRoot, plain, dfkDiffCode, At), ""
      # POSIX permits a newline in a directory name, and the name of a cloned
      # checkout is chosen by whoever wrote the `git clone` command.
      let odd = tmp / "odd\ncheckout"
      createDir(odd)
      let oddId = checkoutIdentity(odd)
      ck oddId.len > 0 and oddId != plainId
      ckEq grantExecutableTier(userRoot, odd, dfkVisualiserCode,
                               contentDigest("v1"), At), ""
      ckEq revokeExecutableTier(userRoot, odd, dfkVisualiserCode, At), ""
      let parse = loadProjectTrust(userRoot)
      ckEq parse.problems.len, 0
      # One row per decision: the newline did not become a row of its own.
      ckEq parse.ledger.entries.len, 3
      ckEq parse.ledger.stateOf(oddId, dfkVisualiserCode), tsRevoked
      ckEq noteOf(parse.ledger, plainId, dfkDiffCode, tdRevoked), plain
      ckEq noteOf(parse.ledger, oddId, dfkVisualiserCode, tdRevoked),
           UnrepresentablePathNote
    else:
      # Nothing to build here (see `ExpectedAssertions`); the ten assertions
      # above are counted so the tally stays one number on every platform.
      countedAssertions += 10

  test "upkeep forgets a reused inode's entry and keeps a moved checkout whose old path holds another repository":
    # Upkeep forgets an entry only when the directory at its recorded path has
    # the SAME (device, inode) and a DIFFERENT identity: the inode was reused,
    # so no directory anywhere carries the old identity. A path that now holds
    # a DIFFERENT inode proves nothing — the checkout may have moved — and its
    # grant and its revocation must survive.
    let oldPath = tmp / "checkout"
    createDir(oldPath)
    let id = checkoutIdentity(oldPath)
    ck id.len > 0
    ckEq grantExecutableTier(userRoot, oldPath, dfkVisualiserCode,
                             contentDigest("v1"), At), ""
    ckEq revokeExecutableTier(userRoot, oldPath, dfkDiffCode, At), ""
    # The checkout is MOVED: a rename keeps the directory, so the identity...
    let newPath = tmp / "checkout-moved"
    moveDir(oldPath, newPath)
    ckEq checkoutIdentity(newPath), id
    # ...and a different repository is created where it was recorded.
    createDir(oldPath)
    let squatter = checkoutIdentity(oldPath)
    ck squatter.len > 0 and deviceAndInode(squatter).len > 0 and
       deviceAndInode(squatter) != deviceAndInode(id)
    # Beside them, an entry that can never be admitted again: recorded at the
    # same path for the squatter's own (device, inode) under a birth time that
    # is not its own — a reused inode.
    let reused = "fs2:" & deviceAndInode(squatter) & ":0.0"
    ck reused != squatter
    ckEq updateProjectTrust(userRoot, proc(l: var ProjectTrustLedger) =
      discard l.grant(reused, dfkVisualiserCode, contentDigest("old"), At,
                      oldPath)), ""
    let noneSeen: seq[(RepositoryIdentity, string)] = @[]
    let u = keepProjectTrust(userRoot, noneSeen)
    ckEq u.failure, ""
    ckEq u.forgotten, @[reused]
    let after = loadProjectTrust(userRoot).ledger
    ckEq after.stateOf(id, dfkVisualiserCode), tsGranted
    ckEq after.stateOf(id, dfkDiffCode), tsRevoked
    # The session that sees the checkout at its new path brings both of its
    # notes up to date, so the next upkeep asks about the right directory.
    let v = keepProjectTrust(userRoot, @[(id, newPath)])
    ck v.forgotten.len == 0 and v.reannotated == 2
    ckEq noteOf(loadProjectTrust(userRoot).ledger, id, dfkVisualiserCode,
                tdGranted), newPath

# ---------------------------------------------------------------------------

whenEveryTestRan "the tally":
  # A `setup` that failed to create a directory, or a case that returned
  # early, cannot reach the end of this file with the right number.
  check countedAssertions == ExpectedAssertions
