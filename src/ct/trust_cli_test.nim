## trust_cli_test.nim — the user's decisions about folders, on a real disk:
## the ledger rows, the one answer, the refused folders and `ct trust`.
##
## Compile and run:
##   nim c -r src/ct/trust_cli_test.nim

import std/[json, os, strutils, unittest]
from std/unicode import Rune, `$`
when defined(posix):
  import std/posix

import ./trust_cli
import ./launch/[grant_store, project_trust_store, workspace_trust_store]
import ../common/[ct_home, project_trust]

const
  At = "2026-12-31T00:00:00Z"
  Digest = "sha256:" & "11".repeat(32)

let Keeps = MountTable(readable: true, mounts: @[MountFacts(found: true,
  id: 1, parent: 0, mountPoint: "/", fsType: "ext4", source: "/dev/test",
  major: 8)])
  ## One disk that keeps decisions, whatever this host's mounts are: CI runs
  ## these suites in a user namespace, where every mount keeps none. The
  ## volume rules have their own tests below.

type World = object
  base, user: string

var worlds = 0

proc newWorld(): World =
  inc worlds
  let base = expandFilename(getTempDir()) /
    ("ct-trust-" & $getCurrentProcessId() & "-" & $worlds)
  removeDir(base)
  createDir(base / "work" / "app" / "nested")
  createDir(base / "user")
  World(base: base, user: base / "user")

proc work(w: World): string = w.base / "work"
proc app(w: World): string = w.base / "work" / "app"
proc ledgerText(w: World): string = readFile(projectTrustLedgerPath(w.user))

template withEnv(name, value: string; body: untyped) =
  let before = getEnv(name)
  let had = existsEnv(name)
  putEnv(name, value)
  try: body
  finally:
    if had: putEnv(name, before) else: delEnv(name)

suite "what a folder decision covers":

  test "a folder nobody decided about is restricted and was never asked":
    let w = newWorld()
    let a = workspaceTrust(w.app, w.user, mounts = Keeps)
    check not a.trusted
    check not a.answered
    check a.workspace == w.app
    check a.problem == ""

  test "a trusted folder covers what is in it, and nothing beside or above it":
    let w = newWorld()
    createDir(w.work / "other")
    check trustFolder(w.app, At, w.user, mounts = Keeps) == ""
    check workspaceTrust(w.app, w.user, mounts = Keeps).trusted
    let nested = workspaceTrust(w.app / "nested", w.user, mounts = Keeps)
    check nested.trusted
    check nested.folder == w.app
    check nested.by.at == At
    check not workspaceTrust(w.work / "other", w.user, mounts = Keeps).trusted
    check not workspaceTrust(w.work, w.user, mounts = Keeps).trusted

  test "the folder above covers a project that comes later":
    let w = newWorld()
    check trustFolder(w.work, At, w.user, mounts = Keeps) == ""
    createDir(w.work / "later")
    check workspaceTrust(w.work / "later", w.user, mounts = Keeps).folder == w.work

  test "a moved folder keeps its trust, another one at the old path has none":
    let w = newWorld()
    if birthMarker(w.app).len == 0:
      checkpoint("this file system reports no birth time")
      fail()
    check trustFolder(w.app, At, w.user, mounts = Keeps) == ""
    moveDir(w.app, w.base / "moved")
    createDir(w.app)
    check workspaceTrust(w.base / "moved", w.user, mounts = Keeps).trusted
    check not workspaceTrust(w.app, w.user, mounts = Keeps).trusted

  test "a link inside a trusted folder does not bring its target in":
    let w = newWorld()
    createDir(w.base / "outside")
    createSymlink(w.base / "outside", w.app / "link")
    check trustFolder(w.app, At, w.user, mounts = Keeps) == ""
    let a = workspaceTrust(w.app / "link", w.user, mounts = Keeps)
    check a.workspace == w.base / "outside"
    check not a.trusted
    # The other way round, a link TO a trusted folder is that folder.
    createSymlink(w.app, w.base / "alias")
    check workspaceTrust(w.base / "alias", w.user, mounts = Keeps).trusted

  test "a folder name with a line break records one decision":
    let w = newWorld()
    let victim = checkoutIdentity(w.app)
    let evil = w.work / ("x\ngrant\t" & victim & "\tfolder\t\t" & At & "\tx")
    createDir(evil)
    check trustFolder(evil, At, w.user, mounts = Keeps) == ""
    check workspaceTrust(evil, w.user, mounts = Keeps).trusted
    check not workspaceTrust(w.app, w.user, mounts = Keeps).trusted
    check loadProjectTrust(w.user).ledger.standing.len == 1

suite "how two folders are told apart":

  test "a folder moved on its disk keeps its trust":
    let e = FolderEntry(identity: "fs2:41:7:100.5", decision: fdTrusted,
                        path: "/a")
    check e.sameFolder("fs2:41:7:100.5", "/a")
    check e.sameFolder("fs2:41:7:100.5", "/b")

  test "a disk that got a new device number keeps its trust":
    let e = FolderEntry(identity: "fs2:41:7:100.5", decision: fdTrusted,
                        path: "/a")
    check e.sameFolder("fs2:99:7:100.5", "/a")

  test "moved and on a new device at once is another folder":
    let e = FolderEntry(identity: "fs2:41:7:100.5", decision: fdTrusted,
                        path: "/a")
    check not e.sameFolder("fs2:99:7:100.5", "/b")
    check not e.sameFolder("fs2:41:7:100.6", "/a")
    check not e.sameFolder("fs2:41:8:100.5", "/a")
    check not e.sameFolder("fs1:41:7", "/a")

  test "a second file system with the same file id and birth time is another folder":
    # A disk image can carry any file id and birth time. Mounted elsewhere it
    # is told apart by its device; a decision whose path could not be recorded
    # is not matched by a lookup that has no path either.
    let e = FolderEntry(identity: "fs2:41:7:100.5", decision: fdTrusted,
                        path: "")
    check not e.sameFolder("fs2:42:7:100.5", "")
    check not e.sameFolder("fs2:42:7:100.5", "/mnt/image/a")
    check e.sameFolder("fs2:41:7:100.5", "")

  test "a withdrawal on another device ends the trust on every device":
    # "The device or the path" is not transitive: trust recorded on device 1,
    # withdrawn after a remount on device 2, must not come back when the
    # folder is moved and device 1 returns.
    var l: ProjectTrustLedger
    check l.recordFolder("fs2:1:7:100.5", fdTrusted, At, "/media/d/proj") ==
      troRecorded
    check l.decisionOn("fs2:2:7:100.5", "/media/d/proj").decision == fdTrusted
    check l.recordFolder("fs2:2:7:100.5", fdWithdrawn, At, "/media/d/proj") ==
      troRecorded
    check l.decisionOn("fs2:1:7:100.5", "/media/d/moved").decision ==
      fdWithdrawn
    check l.standing.len == 0

  test "without one the device and the path must match too":
    let e = FolderEntry(identity: "fs1:41:7", decision: fdTrusted, path: "/a")
    check e.sameFolder("fs1:41:7", "/a")
    check not e.sameFolder("fs1:41:7", "/b")
    check not e.sameFolder("fs1:42:7", "/a")
    check not e.sameFolder("fs1:41:8", "/a")
    check not FolderEntry().sameFolder("", "")

suite "not now, and taking back":

  test "not now is remembered for that folder and gives nothing":
    let w = newWorld()
    check declineFolder(w.app, At, w.user, mounts = Keeps) == ""
    let a = workspaceTrust(w.app, w.user, mounts = Keeps)
    check not a.trusted
    check a.answered
    check not workspaceTrust(w.app / "nested", w.user, mounts = Keeps).answered

  test "a yes after not now counts, and a yes about the folder above too":
    let w = newWorld()
    check declineFolder(w.app, At, w.user, mounts = Keeps) == ""
    check trustFolder(w.work, At, w.user, mounts = Keeps) == ""
    check workspaceTrust(w.app, w.user, mounts = Keeps).trusted
    let w2 = newWorld()
    check declineFolder(w2.app, At, w2.user, mounts = Keeps) == ""
    check trustFolder(w2.app, At, w2.user, mounts = Keeps) == ""
    check workspaceTrust(w2.app, w2.user, mounts = Keeps).trusted

  test "a withdrawn folder is restricted, and is not asked about again":
    let w = newWorld()
    check trustFolder(w.app, At, w.user, mounts = Keeps) == ""
    let taken = withdrawFolder(w.app, At, w.user, mounts = Keeps)
    check taken.problem == ""
    check not taken.still.trusted
    check taken.still.answered
    check loadProjectTrust(w.user).ledger.standing.len == 0

  test "a folder that another decision covers stays trusted, and it says so":
    let w = newWorld()
    check trustFolder(w.work, At, w.user, mounts = Keeps) == ""
    check trustFolder(w.app, At, w.user, mounts = Keeps) == ""
    check workspaceTrust(w.app, w.user, mounts = Keeps).folder == w.app
    let taken = withdrawFolder(w.app, At, w.user, mounts = Keeps)
    check taken.problem == ""
    check taken.still.trusted
    check taken.still.folder == w.work

  test "a withdrawal that cannot be written reports failure":
    # Root writes through any mode, so the fixture is shown to hold first.
    let w = newWorld()
    check trustFolder(w.app, At, w.user, mounts = Keeps) == ""
    let dir = projectTrustLedgerPath(w.user).parentDir
    setFilePermissions(dir, {fpUserRead, fpUserExec})
    defer: setFilePermissions(dir, {fpUserRead, fpUserWrite, fpUserExec})
    expect IOError: writeFile(dir / "probe", "x")
    let taken = withdrawFolder(w.app, At, w.user, mounts = Keeps)
    check taken.problem.len > 0
    check taken.still.trusted
    check runTrustCli(["remove", w.app], w.user, mounts = Keeps).code == 1

  test "a time stamp that cannot be a field is a refusal, not a success":
    let w = newWorld()
    check trustFolder(w.app, At, w.user, mounts = Keeps) == ""
    check withdrawFolder(w.app, "x\ny", w.user, mounts = Keeps).problem.len > 0
    check workspaceTrust(w.app, w.user, mounts = Keeps).trusted

suite "the ledger is shared with the executable tier":

  test "a decision of either kind keeps the other, and rows it cannot read":
    let w = newWorld()
    check trustFolder(w.app, At, w.user, mounts = Keeps) == ""
    let path = projectTrustLedgerPath(w.user)
    writeFile(path, w.ledgerText & "grant\tfs9:1\tsomething-newer\t\t" & At &
      "\tx\n")
    check grantExecutableTier(w.user, w.app, dfkVisualiserCode, Digest, At) == ""
    check trustFolder(w.work, At, w.user, mounts = Keeps) == ""
    check "something-newer" in w.ledgerText
    let ledger = loadProjectTrust(w.user).ledger
    check ledger.standing.len == 2
    check ledger.stateOf(checkoutIdentity(w.app), dfkVisualiserCode) == tsGranted

  test "a row it cannot read keeps its place, also when a checkout is forgotten":
    # The last row decides, so a newer build's grant written back AFTER this
    # build's later revoke would outrank it.
    let f = definitionFileName(dfkVisualiserCode)
    let id = "fs2:1:7:100.5"
    let gone = "fs2:1:9:100.5"
    let newer = ["grant", id, f, Digest, At, "note", "newer"].join("\t")
    var l = parseTrustLedger(TrustLedgerHeader & "\n" &
      ["grant", gone, f, Digest, At].join("\t") & "\n" & newer & "\n").ledger
    check l.revoke(id, dfkVisualiserCode, At) == troRecorded
    check l.forget(gone) == 1
    let lines = l.render.splitLines
    var revoked = -1
    for i, x in lines:
      if x.startsWith("revoke\t" & id & "\t"): revoked = i
    check lines.find(newer) > 0
    check revoked > lines.find(newer)

  test "trusting a folder is not a grant for one definition's bytes":
    let w = newWorld()
    check trustFolder(w.app, At, w.user, mounts = Keeps) == ""
    check loadProjectTrust(w.user).ledger.stateOf(checkoutIdentity(w.app),
      dfkVisualiserCode) == tsUndecided

  test "a ledger that cannot be read trusts nothing and is not overwritten":
    let w = newWorld()
    check trustFolder(w.app, At, w.user, mounts = Keeps) == ""
    let path = projectTrustLedgerPath(w.user)
    let before = w.ledgerText
    setFilePermissions(path, {})
    expect IOError: discard readFile(path)
    let a = workspaceTrust(w.app, w.user, mounts = Keeps)
    check not a.trusted
    check a.problem.len > 0
    check trustFolder(w.work, At, w.user, mounts = Keeps).len > 0
    setFilePermissions(path, {fpUserRead, fpUserWrite})
    check w.ledgerText == before

suite "folders that cannot be trusted":

  proc refused(w: World; folder, why: string) =
    checkpoint(folder)
    let problem = trustFolder(folder, At, w.user, mounts = Keeps)
    check why in problem
    check not fileExists(projectTrustLedgerPath(w.user))

  test "the root, the home folder and the folder that holds the homes":
    let w = newWorld()
    refused(w, "/", "root of the file system")
    withEnv("HOME", w.app):
      refused(w, w.app, "is your home folder")
      refused(w, w.work, "contains your home folder")
      refused(w, w.app / "nested" / "..", "is your home folder")
      createSymlink(w.app, w.base / "homelink")
      refused(w, w.base / "homelink", "is your home folder")
      check trustFolder(w.app / "nested", At, w.user, mounts = Keeps) == ""

  when defined(posix):
    test "the account's own home folder, whatever HOME says":
      let w = newWorld()
      let home = $getpwuid(geteuid()).pw_dir
      withEnv("HOME", w.app):
        if dirExists(home) and home != "/":
          refused(w, home, "is your home folder")
        else:
          checkpoint("this account has no home folder")
          fail()

  test "the temporary folders, and a project inside one is allowed":
    let w = newWorld()
    refused(w, "/tmp", "temporary folder")
    refused(w, "/var/tmp", "temporary folder")
    refused(w, "/var", "contains a temporary folder")
    withEnv("TMPDIR", w.app / "nested"):
      refused(w, w.app / "nested", "is a temporary folder")
      createDir(w.app / "nested" / "project")
      check folderRefusal(w.app / "nested" / "project", mounts = Keeps) == ""
      when not defined(macosx):
        check trustFolder(w.app, At, w.user, mounts = Keeps) == ""

  test "the downloads folder, by its usual name and by the desktop's setting":
    let w = newWorld()
    let home = w.base / "home"
    createDir(home / "Downloads" / "project")
    createDir(home / "in" / "Geladen")
    createDir(home / ".config")
    withEnv("HOME", home):
      withEnv("XDG_CONFIG_HOME", ""):
        refused(w, home / "Downloads", "is your downloads folder")
        when not defined(macosx):
          writeFile(home / ".config" / "user-dirs.dirs",
            "# comment\nXDG_DOWNLOAD_DIR=\"$HOME/in/Geladen\"\n")
          refused(w, home / "in" / "Geladen", "is your downloads folder")
          refused(w, home / "in", "contains your downloads folder")
        check trustFolder(home / "Downloads" / "project", At, w.user, mounts = Keeps) == ""

  test "CodeTracer's own folders and what is in them, even below a trusted one":
    let w = newWorld()
    let own = w.app / "ct"
    createDir(own / "data" / "saves")
    withEnv(CodetracerHomeEnvVar, own):
      refused(w, own / "data", "CodeTracer's own files")
      refused(w, own / "data" / "saves", "CodeTracer's own files")
      # The user root a caller names is CodeTracer's own as well.
      refused(w, w.user, "CodeTracer's own files")
      check trustFolder(w.app, At, w.user, mounts = Keeps) == ""
      check workspaceTrust(w.app / "nested", w.user, mounts = Keeps).trusted
      check not workspaceTrust(own / "data" / "saves", w.user, mounts = Keeps).trusted

  test "a folder that is not there, and a file":
    let w = newWorld()
    writeFile(w.app / "file", "")
    refused(w, w.app / "gone", "not a folder")
    refused(w, w.app / "file", "not a folder")
    refused(w, "", "not a folder")

  test "a row for a refused folder, written by hand, gives nothing":
    let w = newWorld()
    withEnv("HOME", w.work):
      let path = projectTrustLedgerPath(w.user)
      createDir(path.parentDir)
      writeFile(path, "grant\t" & checkoutIdentity(w.work) & "\tfolder\t\t" &
        At & "\t" & w.work & "\n")
      check loadProjectTrust(w.user).ledger.standing.len == 1
      check not workspaceTrust(w.app, w.user, mounts = Keeps).trusted
    check workspaceTrust(w.app, w.user, mounts = Keeps).trusted

suite "ct trust":

  test "add, list and remove show and change the same decisions":
    let w = newWorld()
    check runTrustCli(["list"], w.user, mounts = Keeps).output == "No folder is trusted."
    let added = runTrustCli(["add", w.app], w.user, mounts = Keeps)
    check added.code == 0
    check w.app in added.output
    check workspaceTrust(w.app, w.user, mounts = Keeps).trusted
    check declineFolder(w.work, At, w.user, mounts = Keeps) == ""
    let listed = runTrustCli(["list"], w.user, mounts = Keeps).output.splitLines
    check listed.len == 2
    check listed[0].startsWith("trusted") and listed[0].endsWith(w.app)
    check listed[1].startsWith("not now") and listed[1].endsWith(w.work)
    check runTrustCli(["remove", w.app], w.user, mounts = Keeps).code == 0
    check not workspaceTrust(w.app, w.user, mounts = Keeps).trusted
    check runTrustCli(["remove", w.app], w.user, mounts = Keeps).code == 1

  test "add refuses what the dialog refuses":
    let w = newWorld()
    withEnv("HOME", w.app):
      let r = runTrustCli(["add", w.app], w.user, mounts = Keeps)
      check r.code == 1
      check "is your home folder" in r.error
    check runTrustCli(["list"], w.user, mounts = Keeps).output == "No folder is trusted."

  test "remove names the decision that covers a folder without one of its own":
    let w = newWorld()
    discard runTrustCli(["add", w.work], w.user, mounts = Keeps)
    let r = runTrustCli(["remove", w.app], w.user, mounts = Keeps)
    check r.code == 1
    check r.error.endsWith("it is trusted by the one about " & w.work)
    check workspaceTrust(w.app, w.user, mounts = Keeps).trusted

  test "remove by path says what still covers the folder there now":
    let w = newWorld()
    discard runTrustCli(["add", w.work], w.user, mounts = Keeps)
    discard runTrustCli(["add", w.app], w.user, mounts = Keeps)
    removeDir(w.app)
    createDir(w.app)
    let r = runTrustCli(["remove", w.app], w.user, mounts = Keeps)
    check r.code == 0
    check "still trusted" in r.output
    check r.output.endsWith("decision about " & w.work & ".")

  test "remove takes back a decision about a folder that is gone":
    let w = newWorld()
    discard runTrustCli(["add", w.app], w.user, mounts = Keeps)
    removeDir(w.app)
    check "no longer at this path" in runTrustCli(["list"], w.user, mounts = Keeps).output
    check runTrustCli(["remove", w.app], w.user, mounts = Keeps).code == 0
    check runTrustCli(["list"], w.user, mounts = Keeps).output == "No folder is trusted."

  test "a name with escape sequences is printed without them":
    let w = newWorld()
    let odd = w.work / "a\e[2Jb"
    createDir(odd)
    let r = runTrustCli(["add", odd], w.user, mounts = Keeps)
    check r.code == 0
    check '\e' notin r.output
    check '\e' notin runTrustCli(["list"], w.user, mounts = Keeps).output
    # A C1 control (CSI as one character) and a mark that reverses the line.
    for c in [0x9b, 0x202e]:
      let p = w.work / ("c" & $Rune(c) & "d")
      createDir(p)
      let added = runTrustCli(["add", p], w.user, mounts = Keeps)
      check added.code == 0
      check $Rune(c) notin added.output
      check $Rune(c) notin runTrustCli(["list"], w.user, mounts = Keeps).output

  test "list names a row that is no decision, and does not count it":
    let w = newWorld()
    discard runTrustCli(["add", w.app], w.user, mounts = Keeps)
    let path = projectTrustLedgerPath(w.user)
    writeFile(path, w.ledgerText & "maybe\tfs2:1:2:3.4\tfolder\t\t" & At &
      "\t/x\n")
    let r = runTrustCli(["list"], w.user, mounts = Keeps)
    check "'maybe' is not a decision about a folder" in r.error
    check r.output.splitLines.len == 1

  test "anything else is the usage, and changes nothing":
    let w = newWorld()
    for args in [@["add"], @["list", "x"], @["remove"], @[], @["frob", "x"]]:
      check runTrustCli(args, w.user, mounts = Keeps) == (2, "", TrustUsage)
    check not fileExists(projectTrustLedgerPath(w.user))

suite "volumes that keep no decision":

  test "a disk image, a stick or a FUSE mount keeps no decision":
    proc keeps(point, fs, source: string; major = 8): bool =
      mountKeepsIdentity(MountFacts(found: true, mountPoint: point, fsType: fs,
                                    source: source, major: major), false)
    check keeps("/home", "zfs", "pool/home", 0)
    check keeps("/", "ext4", "/dev/nvme0n1p2", 259)
    check not keeps("/mnt/image", "ext4", "/dev/loop3", 7)
    check not keeps("/mnt/image", "ext4", "/dev/mapper/x", 7)
    check not keeps("/media/u/STICK", "vfat", "/dev/sdb1")
    check not keeps("/run/media/u/STICK", "exfat", "/dev/sdc1")
    check not keeps("/home/u/remote", "fuse.sshfs", "host:/x", 0)
    check not keeps("/home/u/z", "fuseblk", "/dev/sdd1")
    check not keeps("/mnt/c", "9p", "drvfs", 0)
    check keeps("/mediafiles", "ext4", "/dev/sda3")
    check not mountKeepsIdentity(MountFacts(found: true, mountPoint: "/",
      fsType: "ext4", source: "/dev/sda1", major: 8), userNamespace = true)
    let sandbox = MountTable(readable: true, userNamespace: true,
                             mounts: Keeps.mounts)
    check volumeRefusal("/home/u/p", sandbox) == UnkeptSandbox
    check volumeRefusal("/home/u/p", Keeps) == ""

  test "a mount that cannot be read keeps nothing":
    check not mountKeepsIdentity(MountFacts(), false)
    check parseMountInfo("not a mount table\n").len == 0
    check not volumeKeepsIdentity("/home/u/p",
      MountTable(readable: true, mounts: parseMountInfo("garbage")))
    check not volumeKeepsIdentity("/home/u/p",
      MountTable(readable: true, mounts: @[MountFacts(found: true,
        mountPoint: "/elsewhere", fsType: "ext4", source: "/dev/sda1")]))
    check not volumeKeepsIdentity("", Keeps)
    check not volumeKeepsIdentity("home/u/p", Keeps)
    check not volumeKeepsIdentity("/home/u/../../media/u/p", Keeps)
    # One row it cannot read, and the whole table is no answer.
    check parseMountInfo("25 1 8:1 / / rw shared:1 - ext4 /dev/sda1 rw\n" &
                         "26 25 8:2 / /media/x rw\n").len == 0

  test "the mount table is read with its escapes, and the deepest mount decides":
    let table = parseMountInfo(
      "36 25 8:17 / /media/u/My\\040Disk rw,nosuid shared:1 - vfat /dev/sdb1 rw\n" &
      "40 25 0:45 / /home rw shared:2 - zfs pool/home rw\n" &
      "25 1 259:2 / / rw shared:3 - ext4 /dev/nvme0n1p2 rw\n" &
      # A disk mounted at ~/work/data, then sshfs over ~/work: the disk is
      # hidden, and what lies at ~/work/data now is the FUSE mount's.
      "50 40 8:33 / /home/u/work/data rw - ext4 /dev/sdc1 rw\n" &
      "51 40 0:60 / /home/u/work rw - fuse.sshfs host:/w rw\n" &
      # Two mounts stacked on /srv: the upper one is seen.
      "60 25 8:49 / /srv rw - ext4 /dev/sdd1 rw\n" &
      "61 60 7:0 / /srv rw - squashfs /dev/loop0 ro\n")
    check table.len == 7
    let disk = table.mountOf("/media/u/My Disk/project")
    check disk.mountPoint == "/media/u/My Disk"
    check disk.source == "/dev/sdb1"
    check table.mountOf("/home/u/p").mountPoint == "/home"
    check table.mountOf("/homeless").mountPoint == "/"
    check table.mountOf("/usr").major == 259
    check table.mountOf("/home/u/work/data/proj").fsType == "fuse.sshfs"
    check table.mountOf("/srv/x").source == "/dev/loop0"
    check not table.mountOf("relative/path").found
    # A root that is its own parent.
    check parseMountInfo("1 1 0:2 / / rw - rootfs rootfs rw\n").mountOf(
      "/x").fsType == "rootfs"
    when defined(linux):
      # And this host's own table is read, and finds the test folder.
      let here = readMountTable()
      check here.readable
      check here.mounts.mountOf(expandFilename(getTempDir())).found

  test "two images with the same ids, birth time and path get no decision":
    # Whoever makes an image chooses its file ids, birth times and mount path,
    # so on such a volume nothing is recorded and nothing recorded counts.
    let w = newWorld()
    let stick = w.work / "stick"
    createDir(stick / "proj")
    # An internal disk mounted inside the stick keeps decisions about itself,
    # but the walk upwards from it still stops at the stick.
    let inner = stick / "inner"
    createDir(inner / "p")
    let t = MountTable(readable: true, mounts: Keeps.mounts & @[MountFacts(
      found: true, id: 2, parent: 1, mountPoint: stick, fsType: "ext4",
      source: "/dev/loop0", major: 7), MountFacts(found: true, id: 3,
      parent: 2, mountPoint: inner, fsType: "ext4", source: "/dev/sdb1",
      major: 8)])
    check UnkeptVolume in trustFolder(stick, At, w.user, mounts = t)
    check UnkeptVolume in declineFolder(stick, At, w.user, mounts = t)
    check UnkeptVolume in runTrustCli(["add", stick / "proj"], w.user,
                                      mounts = t).error
    check not fileExists(projectTrustLedgerPath(w.user))
    let a = workspaceTrust(stick / "proj", w.user, mounts = t)
    check a.unkept
    check a.unkeptWhy == UnkeptVolume
    check not a.answered
    # A decision about the folder above the mount does not reach onto it, and
    # a row about the image's folder, from the day it was on another volume,
    # gives nothing either.
    check trustFolder(w.work, At, w.user, mounts = t) == ""
    check updateProjectTrust(w.user, proc(l: var ProjectTrustLedger) =
      discard l.recordFolder(checkoutIdentity(stick), fdTrusted, At,
                             realFolder(stick))) == ""
    check not workspaceTrust(stick / "proj", w.user, mounts = t).trusted
    check not workspaceTrust(stick, w.user, mounts = t).trusted
    check workspaceTrust(w.app, w.user, mounts = t).trusted
    let below = workspaceTrust(inner / "p", w.user, mounts = t)
    check not below.unkept
    check not below.trusted

suite "the switch":

  test "a release build leaves workspace trust off":
    # Nothing of workspace trust reaches users before all of it is there:
    # the default is off, and no build file turns it on.
    check not ctWorkspaceTrust
    let root = currentSourcePath().parentDir.parentDir.parentDir
    # And turned on for Windows, the build stops until Windows has it.
    check "when ctWorkspaceTrust and defined(windows):\n  {.error:" in
      readFile(root / "src" / "common" / "workspace_trust.nim")
    const skipped = ["libs", "node_modules", ".git", "examples", "docs",
                     "target", "nimcache", "build", "dist"]
    const testRunners = ["ci/test/trust-dialog-window.sh",
                         "ci/test/trust-host.sh"]
      ## Suites that build the trust code with the switch on to test it.
      ## They build no release; a build file is not one of them.
    var scanned: seq[string]
    var turnedOn: seq[string]
    for path in walkDirRec(root, relative = true,
                           skipSpecial = true):
      let parts = path.split(DirSep)
      var skip = false
      for p in parts[0 .. ^2]:
        if p in skipped: skip = true
      if skip: continue
      let name = parts[^1]
      let (_, _, ext) = name.splitFile
      if ext notin [".nix", ".nims", ".cfg", ".nimble", ".sh", ".yml",
                    ".yaml", ".toml"] and
         name notin ["Justfile", "justfile", "Makefile"]:
        continue
      scanned.add path
      var text = ""
      try: text = readFile(root / path)
      except CatchableError: continue
      if "ctWorkspaceTrust" in text and path notin testRunners:
        turnedOn.add path
    check "flake.nix" in scanned
    check "justfile" in scanned
    check scanned.len >= 20
    check turnedOn.len == 0
    if turnedOn.len > 0: checkpoint("turned on in: " & turnedOn.join(", "))

  test "without the switch ct trust refuses":
    when not ctWorkspaceTrust:
      check trustCommand(@["list"]) == 2

suite "what the desktop asks":
  ## `ct trust answer --json` and `ct trust decline`: how the desktop's main
  ## process reads and records, through the same store (Workspace-Trust.md
  ## §2.3; the desktop never decides itself).

  proc everything(w: World): seq[string] =
    for p in walkDirRec(w.base, yieldFilter = {pcFile, pcDir, pcLinkToFile,
                                               pcLinkToDir}, relative = true):
      result.add p

  test "answer only reads, also when there is no ledger yet":
    let w = newWorld()
    let before = everything(w)
    let r = runTrustCli(["answer", "--json", "--", w.app], w.user,
                        mounts = Keeps)
    check r.code == 0
    check everything(w) == before
    check not fileExists(projectTrustLedgerPath(w.user))
    check parseJson(r.output)["trusted"].getBool == false

  test "answer names the decision, the folder's identity and the levels":
    let w = newWorld()
    check trustFolder(w.work, At, w.user, mounts = Keeps) == ""
    let j = parseJson(trustAnswerJson(w.app / "nested", w.user,
                                      mounts = Keeps).output)
    check j["trusted"].getBool
    check j["workspace"].getStr == w.app / "nested"
    check j["folder"].getStr == w.work
    check j["since"].getStr == At
    check j["identity"].getStr == checkoutIdentity(w.app / "nested")
    check j["identity"].getStr.len > 0
    check j["ledger"].getStr == projectTrustLedgerPath(w.user)
    check j["problem"].getStr == ""
    let levels = j["levels"]
    check levels[0]["folder"].getStr == w.app / "nested"
    check levels[0]["refusal"].getStr == ""
    check levels[1]["folder"].getStr == w.app
    check levels[levels.len - 1]["folder"].getStr == "/"
    check levels[levels.len - 1]["refusal"].getStr.len > 0

  test "a level ct trust add would refuse carries its reason":
    let w = newWorld()
    withEnv("HOME", w.work):
      let j = parseJson(trustAnswerJson(w.app, w.user, mounts = Keeps).output)
      var home = -1
      for i in 0 ..< j["levels"].len:
        if j["levels"][i]["folder"].getStr == w.work: home = i
      check home == 1
      check j["levels"][home]["refusal"].getStr ==
        folderRefusal(w.work, w.user, mounts = Keeps)
      check j["levels"][home]["refusal"].getStr.len > 0

  test "decline is remembered, keeps the folder restricted and answers it":
    let w = newWorld()
    let r = runTrustCli(["decline", "--", w.app], w.user, mounts = Keeps)
    check r.code == 0
    let j = parseJson(trustAnswerJson(w.app, w.user, mounts = Keeps).output)
    check j["answered"].getBool
    check not j["trusted"].getBool

  test "on a volume that keeps nothing, decline is refused and answer says why":
    let w = newWorld()
    let image = MountTable(readable: true, mounts: Keeps.mounts & @[
      MountFacts(found: true, id: 2, parent: 1, mountPoint: w.base,
                 fsType: "ext4", source: "/dev/loop3", major: 7)])
    let r = runTrustCli(["decline", "--", w.app], w.user, mounts = image)
    check r.code == 1
    check not fileExists(projectTrustLedgerPath(w.user))
    let j = parseJson(trustAnswerJson(w.app, w.user, mounts = image).output)
    check j["unkept"].getBool
    check j["unkeptWhy"].getStr == UnkeptVolume
    # The workspace is offered for trust while its windows are open (§2.7),
    # and nothing above it is: trust stored there would not cover it.
    let levels = j["levels"]
    check levels.len >= 3
    check levels[0]["folder"].getStr == w.app
    check levels[0]["refusal"].getStr == ""
    check levels[1]["folder"].getStr == w.work
    check levels[1]["refusal"].getStr == UnkeptVolume
    for i in 1 ..< levels.len:
      check levels[i]["refusal"].getStr.len > 0
    let added = runTrustCli(["add", "--", w.app], w.user, mounts = image)
    check added.code == 1
    check UnkeptVolume in added.output & added.error

  test "above a volume that keeps nothing, a level is refused as not covering it":
    let w = newWorld()
    # Only the workspace is on the image: its parent keeps decisions, and
    # trusting it would still not cover the workspace (§2.7).
    let image = MountTable(readable: true, mounts: Keeps.mounts & @[
      MountFacts(found: true, id: 2, parent: 1, mountPoint: w.app,
                 fsType: "ext4", source: "/dev/loop3", major: 7)])
    check folderRefusal(w.work, w.user, mounts = image) == ""
    let j = parseJson(trustAnswerJson(w.app, w.user, mounts = image).output)
    check j["unkept"].getBool
    check j["levels"][0]["refusal"].getStr == ""
    check j["levels"][1]["folder"].getStr == w.work
    check j["levels"][1]["refusal"].getStr == CoversNoUnkeptFolder

  test "a folder named like an option, with quotes or a line break, stays a folder":
    let w = newWorld()
    let odd = w.base / "-odd \"q\" 'x'\nline"
    createDir(odd)
    check runTrustCli(["add", "--", odd], w.user, mounts = Keeps).code == 0
    let j = parseJson(runTrustCli(["answer", "--json", "--", odd], w.user,
                                  mounts = Keeps).output)
    check j["trusted"].getBool
    check j["workspace"].getStr == odd
    let here = getCurrentDir()
    setCurrentDir(w.base)
    try:
      createDir(w.base / "-x")
      check runTrustCli(["decline", "-x"], w.user, mounts = Keeps).code == 0
      check runTrustCli(["answer", "--json", "-x"], w.user,
                        mounts = Keeps).output.parseJson["answered"].getBool
    finally:
      setCurrentDir(here)

  test "answer and decline take exactly one folder":
    let w = newWorld()
    for args in [@["answer", w.app], @["answer", "--json"],
                 @["answer", "--json", w.app, w.work], @["decline"],
                 @["decline", "--"], @["answer", "--json", "--", w.app, w.work]]:
      checkpoint args.join(" ")
      check runTrustCli(args, w.user, mounts = Keeps).code == 2
