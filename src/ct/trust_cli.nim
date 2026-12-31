## trust_cli.nim — `ct trust add|list|remove` (Workspace-Trust.md §2.3, §2.5):
## the decisions the trust dialog records, from a command line.
##
## It decides nothing itself: `launch/workspace_trust_store` refuses, records
## and answers, for this command and for every dialog.

import std/[json, os, strutils, times, unicode]

import ./launch/workspace_trust_store
import ./launch/project_trust_store

const TrustUsage* = """usage: ct trust add <folder>
       ct trust decline <folder>
       ct trust list
       ct trust remove <folder>
       ct trust answer --json [--] <folder>"""

type TrustCliResult* = tuple[code: int, output, error: string]

func controlRune(c: int): bool =
  ## C0 and C1 controls, and the marks that reorder text on the screen.
  c < 0x20 or c == 0x7f or c in 0x80 .. 0x9f or c == 0x061c or
    c in 0x200e .. 0x200f or c in 0x202a .. 0x202e or c in 0x2066 .. 0x2069

func shown*(s: string): string =
  ## A path as the terminal may print it: a folder's name can hold escape
  ## sequences or reordering marks, which would rewrite the line that names
  ## it. A name that is not UTF-8 shows every byte above ASCII escaped.
  if validateUtf8(s) >= 0:
    for c in s:
      if c < ' ' or c >= '\x7f': result.add "\\x" & c.ord.toHex(2).toLowerAscii
      else: result.add c
    return
  for r in s.runes:
    let c = r.int
    if not controlRune(c): result.add r.toUTF8
    elif c < 0x100: result.add "\\x" & c.toHex(2).toLowerAscii
    else: result.add "\\u{" & c.toHex(4).toLowerAscii & "}"

func shownLines(lines: seq[string]): string =
  for i, l in lines: result.add (if i > 0: "\n" else: "") & shown(l)

proc now(): string = getTime().utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'")

proc describeEntry(e: FolderEntry): string =
  result = (if e.decision == fdTrusted: "trusted   " else: "not now   ") &
    shown(if e.at.len >= 10: e.at[0 .. 9] else: e.at) & "  folder  " &
    shown(e.path)
  if not e.sameFolder(checkoutIdentity(e.path), e.path):
    result.add "  (no longer at this path)"

proc trustList*(userRoot = ""): TrustCliResult =
  let parse = loadProjectTrust(userRoot)
  if parse.ledger.unread.len > 0: return (1, "", shown(parse.ledger.unread))
  var lines: seq[string]
  for e in parse.ledger.standing: lines.add describeEntry(e)
  if lines.len == 0: lines.add "No folder is trusted."
  let problems = parse.problems & parse.ledger.folderProblems
  (0, lines.join("\n"), shownLines(problems))

proc trustAdd*(folder: string; userRoot = "";
               mounts = readMountTable()): TrustCliResult =
  let problem = trustFolder(folder, now(), userRoot, mounts)
  if problem.len > 0: return (1, "", "not trusted: " & shown(problem))
  let real = realFolder(folder)
  (0, "Trusted: " & shown(real) &
    "\nPrograms that projects in this folder choose can run on your " &
    "computer. This also holds for everything that comes there later." &
    "\nTo take it back: " & (if shown(real) == real:
      "ct trust remove " & quoteShell(real)
    else: "ct trust remove, with the path ct trust list shows"), "")

proc trustRemove*(folder: string; userRoot = "";
                  mounts = readMountTable()): TrustCliResult =
  let parse = loadProjectTrust(userRoot)
  if parse.ledger.unread.len > 0: return (1, "", shown(parse.ledger.unread))
  let real = realFolder(folder)
  let here = parse.ledger.decisionOn(checkoutIdentity(real), real)
  if here.decision in {fdTrusted, fdNotNow}:
    let taken = withdrawFolder(folder, now(), userRoot, mounts)
    if taken.problem.len > 0:
      return (1, "", "not taken back: " & shown(taken.problem))
    if taken.still.trusted:
      return (0, "Taken back. " & shown(real) & " is still trusted, by the " &
        "decision about " & shown(taken.still.folder) & ".", "")
    return (0, "Taken back: " & shown(real) & " is restricted.", "")
  # A folder that was deleted or moved is named by the path in the list.
  let named = if folder.isAbsolute: folder.normalizedPath
              else: normalizedPath(getCurrentDir() / folder)
  var found = 0
  for e in parse.ledger.standing:
    if e.path != named: continue
    let problem = withdrawEntry(e, now(), userRoot)
    if problem.len > 0: return (1, "", "not taken back: " & shown(problem))
    inc found
  if found > 0:
    let still = workspaceTrust(named, userRoot, mounts)
    if still.trusted:
      return (0, "Taken back: the decision about the folder that was at " &
        shown(named) & ". The folder there now is still trusted, by the " &
        "decision about " & shown(still.folder) & ".", "")
    return (0, "Taken back: the decision about the folder that was at " &
      shown(named) & ".", "")
  let covering = workspaceTrust(folder, userRoot, mounts)
  if covering.trusted:
    return (1, "", "there is no decision about " & shown(real) &
      " itself; it is trusted by the one about " & shown(covering.folder))
  (1, "", "there is no decision about " & shown(named))

proc trustDecline*(folder: string; userRoot = "";
                   mounts = readMountTable()): TrustCliResult =
  ## "Not now", as the dialog records it (§2.3): the workspace stays
  ## restricted and the next opening does not ask.
  let problem = declineFolder(folder, now(), userRoot, mounts)
  if problem.len > 0: return (1, "", "not recorded: " & shown(problem))
  (0, "Not now: " & shown(realFolder(folder)) & " stays restricted.", "")

const CoversNoUnkeptFolder* =
  "would not cover a folder on a volume that keeps no decision"
    ## §2.7: a stored decision about a folder elsewhere never covers one there.

proc levelsOf(workspace, userRoot: string; mounts: MountTable;
              unkept: bool): JsonNode =
  ## The workspace and every folder above it, nearest first, each with the
  ## reason it cannot be trusted ("" when it can). The dialog offers those
  ## without a reason and names the others (§2.2); `folderRefusal` is the
  ## check `ct trust add` makes, so the dialog never offers what the command
  ## would refuse.
  ##
  ## On a volume that keeps no decision (`unkept`, §2.7) the workspace is
  ## offered for trust that lasts while its windows are open, refused only
  ## for the other reasons, and no folder above it is offered: trust stored
  ## for one would not cover the workspace.
  result = newJArray()
  var dir = workspace
  while dir.len > 0:
    var refusal = folderRefusal(dir, userRoot, mounts,
                                forWindowOnly = unkept and dir == workspace)
    if unkept and dir != workspace and refusal.len == 0:
      refusal = CoversNoUnkeptFolder
    result.add %*{"folder": dir, "refusal": refusal}
    let up = parentDir(dir)
    if up.len == 0 or up == dir: break
    dir = up

proc trustAnswerJson*(folder: string; userRoot = "";
                      mounts = readMountTable()): TrustCliResult =
  ## `ct trust answer --json -- <folder>`: what the desktop's main process
  ## asks before it shows a workspace, as one line of JSON. It only reads:
  ## no ledger, folder or file is created, also when there is none yet.
  ##
  ## `identity` is the folder's identity at the moment of the answer, so the
  ## caller can tell when another folder was put at the same path since.
  ## Paths are not escaped for a terminal here: JSON carries every byte, and
  ## the reader shows them as it must.
  let a = workspaceTrust(folder, userRoot, mounts)
  let body = %*{
    "workspace": a.workspace,
    "identity": (if a.workspace.len > 0: checkoutIdentity(a.workspace) else: ""),
    "trusted": a.trusted, "answered": a.answered, "folder": a.folder,
    "since": (if a.trusted: a.by.at else: ""),
    "unkept": a.unkept, "unkeptWhy": a.unkeptWhy, "problem": a.problem,
    "ledger": projectTrustLedgerPath(userRoot),
    "levels": (if a.workspace.len > 0: levelsOf(a.workspace, userRoot, mounts, a.unkept)
               else: newJArray())}
  (0, $body, "")

func folderArg(args: openArray[string]; at: int; folder: var string): bool =
  ## The one folder at `args[at]`, or after a `--` there. A folder whose name
  ## begins with `-` is a folder in either form: the words are counted, not
  ## read as options.
  if args.len == at + 2 and args[at] == "--":
    folder = args[at + 1]
    return true
  if args.len == at + 1 and args[at] != "--":
    folder = args[at]
    return true

proc runTrustCli*(args: openArray[string]; userRoot = "";
                  mounts = readMountTable()): TrustCliResult =
  var folder: string
  if args.len == 1 and args[0] == "list": return trustList(userRoot)
  if args.len == 0: return (2, "", TrustUsage)
  case args[0]
  of "add":
    if folderArg(args, 1, folder): return trustAdd(folder, userRoot, mounts)
  of "remove":
    if folderArg(args, 1, folder): return trustRemove(folder, userRoot, mounts)
  of "decline":
    if folderArg(args, 1, folder): return trustDecline(folder, userRoot, mounts)
  of "answer":
    if args.len >= 2 and args[1] == "--json" and folderArg(args, 2, folder):
      return trustAnswerJson(folder, userRoot, mounts)
  else: discard
  (2, "", TrustUsage)

proc trustCommand*(args: seq[string]): int =
  ## `ct trust ...` as the command line runs it.
  when ctWorkspaceTrust:
    let r = runTrustCli(args)
    if r.output.len > 0: echo r.output
    if r.error.len > 0: stderr.writeLine r.error
    r.code
  else:
    stderr.writeLine "ct trust is not part of this build"
    2
