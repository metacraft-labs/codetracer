## workspace_trust_gate_test.nim — may a program the project chose start now:
## the one question every start asks, on a real disk.
##
## Compile and run:
##   nim c -r src/ct/launch/workspace_trust_gate_test.nim

import std/[os, strutils, unittest]

import ./[project_trust_store, workspace_trust_gate, workspace_trust_store]
import ../../common/workspace_trust_words

const At = "2026-12-31T00:00:00Z"

let Keeps = MountTable(readable: true, mounts: @[MountFacts(found: true,
  id: 1, parent: 0, mountPoint: "/", fsType: "ext4", source: "/dev/test",
  major: 8)])
  ## One disk that keeps decisions, whatever this host's mounts are.

let KeepsNothing = MountTable(readable: true, mounts: @[MountFacts(found: true,
  id: 1, parent: 0, mountPoint: "/", fsType: "fuse.sshfs", source: "remote",
  major: 0)])
  ## Every folder on a volume that keeps no decision (§2.7).

type World = object
  base, user: string

var worlds = 0

proc newWorld(): World =
  inc worlds
  let base = expandFilename(getTempDir()) /
    ("ct-gate-" & $getCurrentProcessId() & "-" & $worlds)
  removeDir(base)
  createDir(base / "work" / "app")
  createDir(base / "user")
  World(base: base, user: base / "user")

proc app(w: World): string = w.base / "work" / "app"
proc identity(folder: string): string = $checkoutIdentity(folder)

proc verdict(w: World; decided: string; kind = skTask; held = false;
             mounts = Keeps): StartVerdict =
  workspaceStartVerdict(w.app, decided, kind, held, w.user, mounts,
                        enabled = true)

suite "may a program the project chose start":

  test "nothing starts in a folder nobody trusted":
    let w = newWorld()
    for kind in StartKind:
      let v = w.verdict(identity(w.app), kind)
      check not v.allowed
      check v.reason == Restricted
      check v.lift == trustCommandLine(w.app)

  test "the line that lifts a refusal keeps a path a shell would split in one word":
    let w = newWorld()
    let odd = w.base / "work" / "it's a dir"
    createDir(odd)
    let v = workspaceStartVerdict(odd, identity(odd), skTask, false, w.user,
                                  Keeps, enabled = true)
    check not v.allowed
    check v.lift == "ct trust add '" & w.base & "/work/it'\\''s a dir'"

  test "a task, the build command and a recording may be run once, nothing else":
    let w = newWorld()
    for kind in StartKind:
      check w.verdict(identity(w.app), kind).mayRunOnce ==
        (kind in {skTask, skBuild, skRecord})

  test "everything starts in a trusted folder":
    let w = newWorld()
    check trustFolder(w.app, At, w.user, Keeps).len == 0
    for kind in StartKind:
      check w.verdict(identity(w.app), kind).allowed

  test "trust given to the folder above covers the start":
    let w = newWorld()
    check trustFolder(w.base / "work", At, w.user, Keeps).len == 0
    check w.verdict(identity(w.app)).allowed

  test "trust given in another process counts at the next start":
    let w = newWorld()
    let decided = identity(w.app)
    check not w.verdict(decided).allowed
    check trustFolder(w.app, At, w.user, Keeps).len == 0
    check w.verdict(decided).allowed

  test "a withdrawal counts at the next start, though no watch saw the ledger change":
    # REQUIRED (dm-mgr, 31 December): `ct trust remove` from another process,
    # with the ledger replaced by a rename, stops the next start.
    let w = newWorld()
    let decided = identity(w.app)
    check trustFolder(w.app, At, w.user, Keeps).len == 0
    check w.verdict(decided).allowed
    let ledger = projectTrustLedgerPath(w.user)
    let other = newWorld()
    copyFile(ledger, other.base / "ledger-before")
    check withdrawFolder(w.app, At, w.user, Keeps).problem.len == 0
    let after = readFile(ledger)
    # Put the withdrawn ledger back by a rename, as an editor or another
    # program writing a new file would: a watch on the old file sees nothing.
    writeFile(other.base / "ledger-new", after)
    moveFile(other.base / "ledger-before", ledger)
    check w.verdict(decided).allowed
    moveFile(other.base / "ledger-new", ledger)
    let v = w.verdict(decided)
    check not v.allowed
    check v.reason == Restricted

  test "another folder put at the path starts nothing until it is asked about":
    # REQUIRED (dm-mgr, 31 December): the folder is replaced between the
    # answer and a task start; the task does not run.
    let w = newWorld()
    check trustFolder(w.base / "work", At, w.user, Keeps).len == 0
    let decided = identity(w.app)
    check w.verdict(decided).allowed
    moveDir(w.app, w.base / "app-before")
    createDir(w.app)
    check identity(w.app) != decided
    let v = w.verdict(decided)
    check not v.allowed
    check v.replaced
    check v.reason == FolderReplaced
    check not v.mayRunOnce
    # Asked about afresh, the new folder is covered by the trust above it.
    check w.verdict(identity(w.app)).allowed

  test "a folder that is gone starts nothing":
    let w = newWorld()
    let decided = identity(w.app)
    check trustFolder(w.app, At, w.user, Keeps).len == 0
    removeDir(w.app)
    let v = w.verdict(decided)
    check not v.allowed
    check v.reason == NotAFolder
    check not v.mayRunOnce

  test "not now and a declined folder start nothing":
    let w = newWorld()
    check declineFolder(w.app, At, w.user, Keeps).len == 0
    check not w.verdict(identity(w.app)).allowed

  test "a ledger that cannot be read starts nothing and says so":
    let w = newWorld()
    check trustFolder(w.app, At, w.user, Keeps).len == 0
    let ledger = projectTrustLedgerPath(w.user)
    setFilePermissions(ledger, {})  # there, but it cannot be read
    let v = w.verdict(identity(w.app))
    setFilePermissions(ledger, {fpUserRead, fpUserWrite})
    check not v.allowed
    check v.reason == Unreadable
    check "could not read" in v.detail
    check not v.mayRunOnce  # nor once: nothing says which folder it would be

  test "on a volume that keeps nothing, only trust held by that window starts it":
    let w = newWorld()
    let decided = identity(w.app)
    let refused = w.verdict(decided, mounts = KeepsNothing)
    check not refused.allowed
    check refused.lift == ""  # no `ct trust` line lifts it there
    check w.verdict(decided, held = true, mounts = KeepsNothing).allowed
    # Held trust is for the folder that window asked about, not another one.
    check not w.verdict("", held = true, mounts = KeepsNothing).allowed
    moveDir(w.app, w.base / "app-before")
    createDir(w.app)
    check not w.verdict(decided, held = true, mounts = KeepsNothing).allowed

  test "held trust counts for nothing where decisions are kept":
    let w = newWorld()
    check not w.verdict(identity(w.app), held = true).allowed

  test "with the switch off every start goes ahead, as before":
    let w = newWorld()
    check workspaceStartVerdict(w.app, "", skTask, false, w.user, Keeps,
                                enabled = false).allowed
    when not defined(ctWorkspaceTrust):
      check workspaceStartVerdict(w.app, "", skTask, false, w.user, Keeps).allowed

  test "a start no window asked about is judged by the ledger alone":
    let w = newWorld()
    check not w.verdict("").allowed
    check trustFolder(w.app, At, w.user, Keeps).len == 0
    check w.verdict("").allowed

  test "trust reaches the workspace's own folders and none beside it":
    check withinFolder("/work/app", "/work/app")
    check withinFolder("/work/app/src/deep", "/work/app")
    check withinFolder("/work/app/src", "/work/app/")
    check not withinFolder("/work/apple", "/work/app")  # a name that only begins alike
    check not withinFolder("/work", "/work/app")
    check not withinFolder("", "/work/app")
    check not withinFolder("/work/app", "")
    check withinFolder("C:\\work\\app\\src", "C:\\work\\app")
    check not withinFolder("C:\\work\\apple", "C:\\work\\app")
