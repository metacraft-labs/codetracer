## trust_cli.nim — `ct trust add|list|remove` (Workspace-Trust.md §2.3, §2.5):
## the decisions the trust dialog records, from a command line.
##
## It decides nothing itself: `launch/workspace_trust_store` refuses, records
## and answers, for this command and for every dialog.

import std/[os, strutils, times, unicode]

import ./launch/workspace_trust_store
import ./launch/project_trust_store

const TrustUsage* = """usage: ct trust add <folder>
       ct trust list
       ct trust remove <folder>"""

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

proc runTrustCli*(args: openArray[string]; userRoot = "";
                  mounts = readMountTable()): TrustCliResult =
  if args.len == 1 and args[0] == "list": return trustList(userRoot)
  if args.len == 2 and args[0] == "add":
    return trustAdd(args[1], userRoot, mounts)
  if args.len == 2 and args[0] == "remove":
    return trustRemove(args[1], userRoot, mounts)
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
