## launch/workspace_trust_store.nim — the one answer to "is this folder
## trusted, and by which decision" (Workspace-Trust.md §2), and the three
## things a user can decide about a folder.
##
## `workspaceTrust` is what every front end asks before it starts a program a
## project chose, and what the mark and the dialog show. `trustFolder`,
## `declineFolder` and `withdrawFolder` record a decision; `ct trust` and the
## dialogs call the same three, so they refuse the same folders.
##
## The rows are `common/workspace_trust`'s; the file, its lock and the identity
## of a folder are `project_trust_store`'s.

import std/[os, strutils]
when defined(posix):
  import std/posix
when defined(windows):
  import std/winlean

import ../../common/[ct_home, workspace_trust]
import ./grant_store
import ./project_trust_store

export workspace_trust

type
  TrustAnswer* = object
    ## The zero value is a restricted workspace that was never asked about.
    trusted*: bool
    by*: FolderEntry
      ## The decision that applies, when `trusted`.
    folder*: string
      ## The folder that decision is about, by its path today: the workspace,
      ## or a folder above it.
    answered*: bool
      ## The user said "not now" about this workspace, or took its trust back:
      ## opening it shows no dialog.
    workspace*: string
      ## The real path that was asked about, or "" when there is no such folder.
    problem*: string
      ## Why nothing could be looked up. The workspace is restricted then.
    unkept*: bool
      ## The workspace lies on a volume where no decision is kept (§2.7): no
      ## stored decision covers it, and "not now" is not remembered there.
    unkeptWhy*: string
      ## Why, when `unkept`: `UnkeptVolume` or `UnkeptSandbox`.

  WithdrawalAnswer* = object
    problem*: string
      ## Not "" when the trust is still in force because it was not taken back.
    still*: TrustAnswer
      ## What holds for the folder now: another decision may still cover it.

when defined(windows):
  proc getFinalPathNameByHandleW(handle: Handle; path: WideCString;
                                 size, flags: int32): int32 {.
    stdcall, dynlib: "kernel32", importc: "GetFinalPathNameByHandleW".}

proc realFolder*(path: string): string =
  ## The folder's path with every link resolved, or "" when there is no such
  ## folder. A link inside a trusted folder does not bring its target in.
  if path.len == 0: return ""
  try:
    if not dirExists(path): return ""
    when defined(windows):
      # `expandFilename` leaves links and junctions in place here.
      const
        OpenExisting = 3'i32
        BackupSemantics = 0x02000000'i32
        ShareAll = 7'i32
      let h = createFileW(newWideCString(path), 0, ShareAll, nil, OpenExisting,
                          BackupSemantics, 0)
      if h == INVALID_HANDLE_VALUE: return ""
      defer: discard closeHandle(h)
      var buf = newWideCString(32768)
      let n = getFinalPathNameByHandleW(h, buf, 32767, 0)
      if n <= 0 or n >= 32767: return ""
      result = $buf
      if result.startsWith(r"\\?\UNC\"): result = r"\\" & result[8 .. ^1]
      elif result.startsWith(r"\\?\"): result = result[4 .. ^1]
    else:
      result = expandFilename(path)
  except CatchableError:
    return ""

iterator upwards(realPath: string): string =
  ## The folder and every folder above it, the root included.
  var dir = realPath
  while dir.len > 0:
    yield dir
    let up = dir.parentDir
    if up.len == 0 or up == dir: break
    dir = up

# ---------------------------------------------------------------------------
# Volumes where no decision is kept (§2.7)
# ---------------------------------------------------------------------------
#
# Whoever makes a disk image, a stick or a FUSE file system chooses its file
# ids and birth times, and the system hands its device numbers and mount paths
# out again. A folder there can look exactly like one the user decided about,
# so on a volume that can appear without administrator rights no decision is
# recorded or read. Anything that cannot be read counts as such a volume.

type
  MountFacts* = object
    ## The mount a folder lies on, as the mount table says.
    found*: bool
    id*, parent*: int
      ## The mount's id and its parent's (proc(5)): what lies on top of what.
    mountPoint*, fsType*, source*: string
    major*: int
      ## Of the mounted device; -1 when unknown.

  MountTable* = object
    ## The mounts, as data, so that a test can describe two disk images.
    readable*: bool
      ## False where there is no table to read (not Linux, or unreadable):
      ## the system is asked about each folder instead.
    userNamespace*: bool
      ## This process runs in a user namespace, where an ordinary user can
      ## mount anything.
    mounts*: seq[MountFacts]

func unescapeMountField(s: string): string =
  ## /proc/self/mountinfo writes space, tab, newline and backslash as \ooo.
  var i = 0
  while i < s.len:
    if s[i] == '\\' and i + 3 <= s.high and
        s[i + 1] in {'0' .. '3'} and s[i + 2] in {'0' .. '7'} and
        s[i + 3] in {'0' .. '7'}:
      result.add chr((s[i + 1].ord - '0'.ord) * 64 +
                     (s[i + 2].ord - '0'.ord) * 8 + (s[i + 3].ord - '0'.ord))
      i += 4
    else:
      result.add s[i]
      inc i

func parseMountInfo*(text: string): seq[MountFacts] =
  ## The rows of /proc/self/mountinfo (proc(5)). When one row cannot be read
  ## the answer is empty: a folder below that mount would otherwise seem to
  ## lie on the mount around it.
  for line in text.splitLines:
    if line.strip.len == 0: continue
    let f = line.splitWhitespace
    let dash = f.find("-")
    if dash < 6 or dash + 2 >= f.len: return @[]
    var id, parent: int
    try:
      id = parseInt(f[0])
      parent = parseInt(f[1])
    except ValueError:
      return @[]
    let mm = f[2].split(':')
    var major = -1
    if mm.len == 2:
      try: major = parseInt(mm[0])
      except ValueError: discard
    let point = unescapeMountField(f[4])
    if not point.startsWith("/"): return @[]
    result.add MountFacts(found: true, id: id, parent: parent,
                          mountPoint: point, fsType: f[dash + 1],
                          source: unescapeMountField(f[dash + 2]),
                          major: major)

func below(path, mountPoint: string): bool =
  mountPoint == "/" or path == mountPoint or
    path.startsWith(mountPoint & "/")

func mountOf*(mounts: openArray[MountFacts]; realPath: string): MountFacts =
  ## The mount `realPath` lies on, found the way the kernel finds it: from
  ## the root mount down, at each step into the child mount that is crossed
  ## first on the way to the path. A mount that a later one covers is never
  ## reached, and of mounts stacked on one point the top one is.
  var ids: seq[int]
  for m in mounts: ids.add m.id
  # The root: mounted on "/", on a parent outside this table or on itself
  # (proc(5) allows both).
  for m in mounts:
    if m.mountPoint == "/" and (m.parent == m.id or m.parent notin ids):
      result = m
  if not result.found or not realPath.startsWith("/"): return MountFacts()
  # Each step goes down one mount; a table with a cycle in it is no answer.
  for _ in 0 .. mounts.len:
    var next = MountFacts()
    for m in mounts:
      if m.parent != result.id or m.id == result.id: continue
      if not realPath.below(m.mountPoint): continue
      if m.mountPoint.len < result.mountPoint.len: continue
      # The child crossed first is the one with the shortest mount point.
      if not next.found or m.mountPoint.len < next.mountPoint.len or
          (m.mountPoint == next.mountPoint and m.id > next.id):
        next = m
    if not next.found: return
    result = next
  result = MountFacts()

const LoopMajor = 7
  ## Linux's loop devices (Documentation/admin-guide/devices.txt).

func mountKeepsIdentity*(m: MountFacts; userNamespace: bool): bool =
  ## May a decision about a folder on this Linux mount be kept? Only for a
  ## mount an ordinary user cannot make: not a loop device, not FUSE, not
  ## below /media or /run/media (where udisks mounts), not in a user
  ## namespace, and not one that is unknown.
  if not m.found: return false
  if userNamespace: return false
  if m.fsType == "fuse" or m.fsType == "fuseblk" or
      m.fsType.startsWith("fuse."):
    return false
  if m.source.startsWith("/dev/loop") or m.major == LoopMajor: return false
  # WSL's view of Windows drives, where a stick or an image may be.
  if m.fsType in ["9p", "drvfs", "v9fs"]: return false
  for top in ["/media", "/run/media"]:
    if m.mountPoint.below(top) and m.mountPoint != "/": return false
  true

proc readMountTable*(): MountTable =
  ## This process's mounts, where the system has a table of them.
  when defined(linux):
    try:
      result.mounts = parseMountInfo(readFile("/proc/self/mountinfo"))
      result.readable = result.mounts.len > 0
      let uidMap = readFile("/proc/self/uid_map").splitWhitespace
      result.userNamespace = uidMap != @["0", "0", "4294967295"]
    except CatchableError:
      result = MountTable()
  else:
    discard

when defined(macosx):
  # statfs(2).
  const MntLocal = 0x00001000'u32
  type StatFs {.importc: "struct statfs", header: "<sys/mount.h>".} = object
    f_flags: uint32
    f_mntonname: array[1024, char]
    f_mntfromname: array[1024, char]
  proc c_statfs(path: cstring; buf: var StatFs): cint {.
    importc: "statfs", header: "<sys/mount.h>".}

proc systemKeepsIdentity(realPath: string): bool =
  ## Asked where there is no mount table. Closed: what is not known to be
  ## the system's own disk keeps nothing.
  when defined(macosx):
    # The system's volume group only: "/" and its data volume, local, on a
    # disk. An image mounted anywhere else, below the home folder included,
    # has its own mount point. Every other volume, an internal second disk included, keeps
    # nothing until it can be told from an image.
    var st: StatFs
    if c_statfs(realPath.cstring, st) != 0: return false
    let on = $cast[cstring](addr st.f_mntonname[0])
    let src = $cast[cstring](addr st.f_mntfromname[0])
    (st.f_flags and MntLocal) != 0 and src.startsWith("/dev/disk") and
      on in ["/", "/System/Volumes/Data"]
  else:
    # Not available on Windows yet: there every volume keeps nothing.
    false

proc volumeKeepsIdentity*(realPath: string; table = readMountTable()): bool =
  ## May a decision about the folder at `realPath` be recorded and read?
  ## False on a volume that can appear without administrator rights, and
  ## whenever that cannot be told. `realPath` is absolute, with no "." or
  ## "..": anything else keeps nothing.
  if realPath.len == 0 or not realPath.isAbsolute or
      realPath.normalizedPath != realPath:
    return false
  if table.readable:
    return table.mounts.mountOf(realPath).mountKeepsIdentity(
      table.userNamespace)
  systemKeepsIdentity(realPath)

const
  UnkeptVolume* = "is on a volume that can be mounted without " &
    "administrator rights, where CodeTracer keeps no decision"
  UnkeptSandbox* = "is seen from inside a sandbox (a user namespace), " &
    "where CodeTracer keeps no decision"

proc volumeRefusal*(realPath: string; table = readMountTable()): string =
  ## "" when a decision about the folder can be kept, or why not.
  if volumeKeepsIdentity(realPath, table): ""
  elif table.readable and table.userNamespace: UnkeptSandbox
  else: UnkeptVolume

# ---------------------------------------------------------------------------
# Folders that cannot be trusted (§2.2)
# ---------------------------------------------------------------------------

proc accountHome(): string =
  ## The home folder the system has for this account, whatever `HOME` says.
  when defined(posix):
    let pw = getpwuid(geteuid())
    if pw.isNil or pw.pw_dir.isNil: "" else: $pw.pw_dir
  else:
    ""

proc downloadFolders(): seq[string] =
  let home = userHomeDir()
  result.add home / "Downloads"
  result.add getEnv("XDG_DOWNLOAD_DIR")
  when defined(posix) and not defined(macosx):
    # https://www.freedesktop.org/wiki/Software/xdg-user-dirs/: one
    # `XDG_DOWNLOAD_DIR="$HOME/Name"` line, or an absolute path.
    var config = getEnv("XDG_CONFIG_HOME")
    if not config.isAbsolute: config = home / ".config"
    var text = ""
    try: text = readFile(config / "user-dirs.dirs")
    except CatchableError: discard
    for line in text.splitLines:
      let parts = line.strip.split('=', 1)
      if parts.len != 2 or parts[0] != "XDG_DOWNLOAD_DIR": continue
      let value = parts[1].strip(chars = {'"', ' '})
      result.add(if value.startsWith("$HOME/"): home / value[6 .. ^1]
                 else: value)

type
  ReservedFolder = tuple[path, name: string, above: bool]
    ## `above`: the folders that contain it are refused too.

proc reservedFolders(): seq[ReservedFolder] =
  result.add (userHomeDir(), "your home folder", true)
  result.add (accountHome(), "your home folder", true)
  for d in downloadFolders():
    result.add (d, "your downloads folder", true)
  when defined(windows):
    result.add (getTempDir(), "a temporary folder of the system", true)
    result.add (getEnv("SystemRoot") / "Temp",
                "a temporary folder of the system", true)
  else:
    for d in ["/tmp", "/var/tmp", "/dev/shm"]:
      result.add (d, "a temporary folder of the system", true)
    # TMPDIR is the system's own on macOS. Elsewhere a user or a dev shell
    # sets it, at times to a folder inside a project, so only the folder
    # itself is refused there.
    result.add (getEnv("TMPDIR"), "a temporary folder", defined(macosx))

proc ownFolders(userRoot: string): seq[string] =
  ## Where CodeTracer keeps its own files, the user root asked about included.
  result = @[ctDataDir(), ctDataDirIgnoringXdg(), ctConfigDir(), ctStateDir(),
             ctCacheDir(), ctTmpDir(), ctTmpCacheDir(), launcherUserRoot()]
  if userRoot.len > 0: result.add userRoot

proc isOwnFolder(realPath: string; userRoot: string): bool =
  ## Is this one of CodeTracer's own folders, or inside one?
  var own: seq[RepositoryIdentity]
  for d in ownFolders(userRoot):
    let id = checkoutIdentity(d)
    if id.len > 0: own.add id
  for dir in realPath.upwards:
    if checkoutIdentity(dir) in own: return true
  false

proc folderRefusal*(folder: string; userRoot = "";
                    mounts = readMountTable(); forWindowOnly = false): string =
  ## "" when the folder can be trusted, or the reason it cannot, as the end of
  ## a sentence that begins with its path.
  ##
  ## Folders are compared by identity, so another spelling of the same folder
  ## is refused as well.
  ##
  ## `forWindowOnly` asks about trust that is not stored and holds while
  ## windows on the folder are open (§2.7): a volume that keeps no decision
  ## does not refuse that, every other reason does.
  let real = realFolder(folder)
  let id = checkoutIdentity(real)
  if id.len == 0: return "is not a folder this machine can identify"
  if real.parentDir.len == 0 or real.isRootDir:
    return "is the root of the file system"
  if isOwnFolder(real, userRoot): return "holds CodeTracer's own files"
  if not forWindowOnly:
    let volume = volumeRefusal(real, mounts)
    if volume.len > 0: return volume
  # The folder that IS a reserved one is named before one it only contains:
  # with HOME set below the account's home, the account's home is both.
  var contains = ""
  for r in reservedFolders():
    if not r.path.isAbsolute: continue
    let reserved = realFolder(r.path)
    if reserved.len == 0: continue
    for dir in reserved.upwards:
      if checkoutIdentity(dir) == id:
        if dir == reserved: return "is " & r.name
        if r.above and contains.len == 0: contains = "contains " & r.name
      if not r.above: break
  contains

# ---------------------------------------------------------------------------
# The answer
# ---------------------------------------------------------------------------

proc workspaceTrustIn*(ledger: ProjectTrustLedger; folder: string;
                       userRoot = ""; mounts = readMountTable()): TrustAnswer =
  ## A folder is trusted when it, or a folder above it by its real path, is one
  ## the user trusted. The nearest such decision is the one named.
  result.workspace = realFolder(folder)
  if result.workspace.len == 0:
    result.problem = "'" & folder & "' is not a folder"
    return
  if isOwnFolder(result.workspace, userRoot): return
  let volume = volumeRefusal(result.workspace, mounts)
  if volume.len > 0:
    result.unkept = true
    result.unkeptWhy = volume
    return
  for dir in result.workspace.upwards:
    # A decision about a folder on a volume that keeps none never covers
    # what lies below it: the walk stops at such a mount.
    if not volumeKeepsIdentity(dir, mounts): break
    let e = ledger.decisionOn(checkoutIdentity(dir), dir)
    if dir == result.workspace:
      result.answered = e.decision in {fdNotNow, fdWithdrawn}
    # A decision counts only for a folder that could be trusted today: a
    # ledger row written by hand, or a folder that became the downloads
    # folder, gives nothing.
    if e.decision == fdTrusted and
        folderRefusal(dir, userRoot, mounts).len == 0:
      result.trusted = true
      result.by = e
      result.folder = dir
      return

proc workspaceTrust*(folder: string; userRoot = "";
                     mounts = readMountTable()): TrustAnswer =
  ## IS THIS FOLDER TRUSTED, AND BY WHICH DECISION. Reads the ledger as it is
  ## now, so a decision taken in another process counts at the next question.
  let parse = loadProjectTrust(userRoot)
  result = workspaceTrustIn(parse.ledger, folder, userRoot, mounts)
  if result.problem.len == 0: result.problem = parse.ledger.unread

# ---------------------------------------------------------------------------
# The decisions
# ---------------------------------------------------------------------------

proc decide(folder: string; decision: range[fdWithdrawn .. fdTrusted];
            at, userRoot: string; mounts: MountTable): string =
  ## Record one decision, and read it back: "" only when it is in force.
  let real = realFolder(folder)
  let id = checkoutIdentity(real)
  if id.len == 0: return "'" & folder & "' is not a folder this machine can identify"
  # A withdrawal is always written; a trust or a "not now" only where it can
  # be told apart from another folder later.
  if decision != fdWithdrawn:
    let volume = volumeRefusal(real, mounts)
    if volume.len > 0: return "'" & folder & "' " & volume
  var outcome = troNoIdentity
  let failure = updateProjectTrust(userRoot, proc(l: var ProjectTrustLedger) =
    outcome = l.recordFolder(id, decision, at, real))
  if failure.len > 0: return failure
  if not decisionStands(outcome): return outcomeText(outcome)
  # The write is not locked on every platform, so another writer may have
  # replaced it.
  if loadProjectTrust(userRoot).ledger.decisionOn(id, real).decision != decision:
    return "the decision is not in the ledger after writing it"
  ""

proc trustFolder*(folder, at: string; userRoot = "";
                  mounts = readMountTable()): string =
  ## "" when the folder is trusted now, or why it is not.
  let refusal = folderRefusal(folder, userRoot, mounts)
  if refusal.len > 0: return "'" & folder & "' " & refusal
  decide(folder, fdTrusted, at, userRoot, mounts)

proc declineFolder*(folder, at: string; userRoot = "";
                    mounts = readMountTable()): string =
  ## "Not now": the workspace stays restricted and opening it asks no more.
  ## Not recorded on a volume that keeps no decision (`UnkeptVolume`).
  decide(folder, fdNotNow, at, userRoot, mounts)

proc withdrawFolder*(folder, at: string; userRoot = "";
                     mounts = readMountTable()): WithdrawalAnswer =
  ## Take back the decision about this folder.
  result.problem = decide(folder, fdWithdrawn, at, userRoot, mounts)
  result.still = workspaceTrust(folder, userRoot, mounts)

proc withdrawEntry*(entry: FolderEntry; at: string; userRoot = ""): string =
  ## Take back a decision by its row, for a folder that is gone or was moved.
  var outcome = troNoIdentity
  let failure = updateProjectTrust(userRoot, proc(l: var ProjectTrustLedger) =
    outcome = l.recordFolder(entry.identity, fdWithdrawn, at, entry.path))
  if failure.len > 0: return failure
  if not decisionStands(outcome): return outcomeText(outcome)
  let now = loadProjectTrust(userRoot).ledger
  if now.decisionOn(entry.identity, entry.path).decision == fdTrusted:
    return "the withdrawal is not in the ledger after writing it"
  ""
