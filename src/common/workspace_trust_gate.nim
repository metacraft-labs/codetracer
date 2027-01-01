## workspace_trust_gate.nim — may a program the project chose start now?
## The verdict every start asks for (Workspace-Trust.md §2.1), from what was
## read about the workspace at that moment.
##
## Pure, and compiled both natively and to JavaScript: `ct`'s
## `launch/workspace_trust_gate` reads the ledger and the folder itself, the
## desktop's main process reads them through `ct trust answer`, and both judge
## with `verdictOf` here.

import std/strutils
import ./workspace_trust_words

type
  StartKind* = enum
    ## What would start. It decides how a refusal is shown, never whether
    ## trust is needed.
    skLanguageServer = "language server"
    skChecker = "checker"
    skTask = "task"
    skBuild = "build command"
    skRecord = "recording"
    skAgent = "agent"
    skExecutableDefinition = "executable definition"

  StartVerdict* = object
    ## The zero value refuses.
    allowed*: bool
    replaced*: bool
      ## Another folder lies at the path now than the one the window asked
      ## about: it is to be asked about, and nothing it holds starts.
    reason*: string
      ## Why not, for the user, when not `allowed`.
    detail*: string
      ## What went wrong, when the question itself failed (`Unreadable`).
    lift*: string
      ## The `ct trust` line that would lift the refusal, or "" when none
      ## would (§2.3: a command that is not interactive says it).
    mayRunOnce*: bool
      ## The refusal may be answered by "Run this once" (§2.3).

const
  NotAFolder* = "the workspace is not a folder any more"
  FolderReplaced* = "another folder lies at the workspace's path now"
  Restricted* = "the workspace is restricted"
  Unreadable* = "the trust decisions could not be read"
  BeyondWorkspace* = "it would run outside the workspace, in a folder no decision covers"
  StartFolderRestricted* = "the folder it would run in is restricted"
  StartFolderMissing* = "the folder it would run in is not a folder"
  NoFolderKnown* = "no workspace is open, and the folder it would run in is not a folder"
  WorkspaceUnknown* = "which workspace is open is not known"

func withinFolder*(path, folder: string): bool =
  ## `path` is `folder` or lies inside it. Both are real, absolute paths.
  ## Trust does not cover what reaches beyond the workspace (§2.1): a start
  ## whose folder lies outside it is judged by that folder alone.
  if path.len == 0 or folder.len == 0: return false
  let p = path.replace('\\', '/')
  var f = folder.replace('\\', '/')
  if not f.endsWith('/'): f.add '/'
  p & "/" == f or p.startsWith(f)

func offersRunOnce*(kind: StartKind): bool =
  ## A task, the build command and a recording can be run once without trust,
  ## with the exact command shown (§2.3). Nothing else can.
  kind in {skTask, skBuild, skRecord}

type
  StartFacts* = object
    ## What was read about the workspace at the moment of the start.
    workspace*: string       ## its real path, "" when it is no folder
    identityNow*: string     ## its identity at that moment
    trusted*: bool           ## a decision of §2.2 covers it
    unkept*: bool            ## it lies on a volume that keeps no decision
    problem*: string         ## why nothing could be looked up, or ""

func verdictOf*(facts: StartFacts; decidedIdentity: string; kind: StartKind;
                heldForWindow = false): StartVerdict =
  ## THE VERDICT FOR ONE START, from what was read at that moment.
  ## `decidedIdentity` is the identity the window's question was about ("" when
  ## no window asked, as for a command that is not interactive).
  ## `heldForWindow` is trust held by the window alone, on a volume that keeps
  ## no decision (§2.7).
  result.mayRunOnce = offersRunOnce(kind)
  if facts.workspace.len == 0 or facts.identityNow.len == 0:
    result.reason = NotAFolder
    result.mayRunOnce = false
    return
  if decidedIdentity.len > 0 and facts.identityNow != decidedIdentity:
    result.replaced = true
    result.reason = FolderReplaced
    result.mayRunOnce = false
    return
  if facts.problem.len > 0:
    # Nothing could be looked up: the workspace is restricted then, and
    # nothing is offered once either, since nothing says which folder it is.
    result.reason = Unreadable
    result.detail = facts.problem
    result.mayRunOnce = false
    return
  if facts.trusted:
    return StartVerdict(allowed: true)
  if heldForWindow and facts.unkept and decidedIdentity.len > 0:
    # Held only while that window is open on the very folder it asked about.
    return StartVerdict(allowed: true)
  result.reason = Restricted
  if not facts.unkept:
    result.lift = trustCommandLine(facts.workspace)
