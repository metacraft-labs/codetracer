## workspace_trust.nim — the user's decisions about FOLDERS: "trust this
## folder" and "not now" (Workspace-Trust.md §2.2, §2.7).
##
## A folder decision is a row of the project trust ledger
## (`common/project_trust`), beside the per-file grants of the executable tier
## and in the same grammar:
##
##     grant    <identity>  folder  <empty>  <when>  <path>
##     revoke   <identity>  folder  <empty>  <when>  <path>
##     not-now  <identity>  folder  <empty>  <when>  <path>
##
## The last row about a folder is the one in force. `project_trust` carries
## these rows as `otherRows`, verbatim; this module is the only one that reads
## or makes them.
##
## This half is pure. `ct/launch/workspace_trust_store` has the file system:
## where an identity comes from, which folders are refused, and the one answer
## every front end asks for.

import std/strutils

import ./project_trust

const ctWorkspaceTrust* {.booldefine.} = false
  ## Workspace trust as users meet it: `ct trust`, the dialog and the gates
  ## that ask before a project's program starts. Off until all of them are
  ## there, so that no release carries part of it; each piece's tests call
  ## their code directly. A test asserts that no build file turns it on.

when ctWorkspaceTrust and defined(windows):
  {.error: "ctWorkspaceTrust: workspace trust is not available on Windows yet".}

type
  FolderDecision* = enum
    ## The zero value gives nothing.
    fdNone
      ## No row is about this folder.
    fdWithdrawn = "revoke"
    fdNotNow = "not-now"
    fdTrusted = "grant"

  FolderEntry* = object
    identity*: RepositoryIdentity
    decision*: FolderDecision
    at*: string
      ## When, as the caller spelled it. Never parsed.
    path*: string
      ## Where the folder was when the decision was taken. For the reader; it
      ## decides only for a folder whose file system reports no birth time
      ## (`sameFolder`).

func parseFolderRow*(row: string; entry: var FolderEntry): string =
  ## "" and the entry, or why the row is not a folder decision.
  let parts = row.split(TrustFieldSeparator)
  if parts.len != 6:
    return "a folder decision has six tab-separated fields, got " & $parts.len
  if parts[2] != FolderSubject:
    return "'" & parts[2] & "' is not a folder decision"
  if parts[1].len == 0:
    return "the folder's identity is empty"
  if parts[3].len > 0:
    return "a folder decision has no digest"
  for d in [fdWithdrawn, fdNotNow, fdTrusted]:
    if $d == parts[0]:
      entry = FolderEntry(identity: parts[1], decision: d, at: parts[4],
                          path: parts[5])
      return ""
  "'" & parts[0] & "' is not a decision about a folder"

func folderEntries*(ledger: ProjectTrustLedger): seq[FolderEntry] =
  ## Every folder decision, oldest first.
  for row in ledger.otherRows:
    var e: FolderEntry
    if parseFolderRow(row.text, e).len == 0: result.add e

func folderProblems*(ledger: ProjectTrustLedger): seq[string] =
  ## Every folder row that is not a decision, for whoever shows the list.
  for row in ledger.otherRows:
    var e: FolderEntry
    let parts = row.text.split(TrustFieldSeparator)
    if parts.len < 3 or parts[2] != FolderSubject: continue
    let why = parseFolderRow(row.text, e)
    if why.len > 0: result.add why

type
  IdentityParts = object
    device, file, birth: string

func partsOf(identity: RepositoryIdentity): IdentityParts =
  let p = identity.split(':')
  if p.len == 4 and p[0] == "fs2":
    result = IdentityParts(device: p[1], file: p[2], birth: p[3])
  elif p.len == 3 and p[0] == "fs1":
    result = IdentityParts(device: p[1], file: p[2])

func sameFolder*(entry: FolderEntry; identity: RepositoryIdentity;
                 realPath: string): bool =
  ## Is the folder with `identity`, now at `realPath`, the one `entry` is
  ## about?
  ##
  ## The file id and the birth time must match. With a birth time, the device
  ## OR the recorded path must match as well: a folder moved on its disk keeps
  ## its trust, and so does one whose disk got a new device number at a mount
  ## (Btrfs, ZFS and network file systems do that), but not both at once,
  ## since a prepared disk image can carry any file id and birth time it likes.
  ##
  ## Without a birth time a deleted folder's number can come back on another
  ## folder, so the device and the recorded path must both match.
  let a = partsOf(entry.identity)
  let b = partsOf(identity)
  if a.file.len == 0 or a.file != b.file or a.birth != b.birth: return false
  let sameDevice = a.device.len > 0 and a.device == b.device
  let samePath = realPath.len > 0 and entry.path == realPath
  if a.birth.len > 0: sameDevice or samePath
  else: sameDevice and samePath

func sameLineage(a, b: FolderEntry): bool =
  ## Could these two rows be about one folder, seen on two days? With a birth
  ## time: the same file id and birth time, whatever the device and the path.
  ## Without one: the same identity at the same path.
  let x = partsOf(a.identity)
  let y = partsOf(b.identity)
  if x.file.len == 0 or x.file != y.file or x.birth != y.birth: return false
  if x.birth.len > 0: true
  else: x.device == y.device and a.path == b.path

func cancels(later, earlier: FolderEntry): bool =
  ## A "not now" or a withdrawal ends every earlier trust in the same folder,
  ## also one it does not match today: "the device or the path" is not
  ## transitive, so a trust recorded on one device and withdrawn on another
  ## would otherwise come back when the first device does.
  later.decision in {fdNotNow, fdWithdrawn} and earlier.decision == fdTrusted and
    sameLineage(later, earlier)

func decisionOn*(ledger: ProjectTrustLedger; identity: RepositoryIdentity;
                 realPath: string): FolderEntry =
  ## The decision in force about exactly this folder. A decision about a folder
  ## above it is the caller's walk (`workspace_trust_store.workspaceTrust`).
  let all = ledger.folderEntries
  for i in countdown(all.high, 0):
    if all[i].sameFolder(identity, realPath):
      for j in i + 1 .. all.high:
        if all[j].cancels(all[i]): return all[j]
      return all[i]

func standing*(ledger: ProjectTrustLedger): seq[FolderEntry] =
  ## What a user can see and take back: for each folder the last decision,
  ## when it is a trust or a "not now".
  let all = ledger.folderEntries
  for i, e in all:
    if e.decision notin {fdTrusted, fdNotNow}: continue
    var replaced = false
    for j in i + 1 .. all.high:
      if all[j].sameFolder(e.identity, e.path) or all[j].cancels(e):
        replaced = true
    if not replaced: result.add e

proc recordFolder*(ledger: var ProjectTrustLedger;
                   identity: RepositoryIdentity;
                   decision: range[fdWithdrawn .. fdTrusted];
                   at, realPath: string): TrustRecordOutcome =
  ## Append one folder decision. The answer says which non-records are benign,
  ## as `project_trust.grant`'s does.
  if identity.len == 0: return troNoIdentity
  if ledger.decisionOn(identity, realPath).decision == decision:
    return troUnchanged
  let path = pathAnnotation(realPath)
  if not representableField(identity) or not representableField(at):
    return troUnwritableField
  ledger.otherRows.add OtherRow(text: [$decision, identity, FolderSubject, "",
                                       at, path].join($TrustFieldSeparator),
                                before: ledger.entries.len)
  troRecorded
