## launch/workspace_trust_gate.nim — may a program the project chose start
## now? The one question every start asks (Workspace-Trust.md §2.1).
##
## A language server, a checker, a task, the project's build command, a
## recording of the project, an agent and an executable definition start only
## in a trusted workspace. `workspaceStartVerdict` answers for one start:
##
## - It reads the ledger as it is at that moment, never a remembered answer, so
##   a decision taken or taken back in another process counts at the next
##   start, also when no watch noticed it.
## - It checks that the folder is still the one the window asked about, by its
##   identity, not by its path: another folder put at the path starts nothing
##   until it is asked about.
##
## Starting is not gated when the switch `ctWorkspaceTrust` is off, as in
## release builds: nothing changes for users until the pieces behind it are in.

import ../../common/[workspace_trust, workspace_trust_gate]
import ./project_trust_store
import ./workspace_trust_store

export workspace_trust_gate

proc workspaceStartVerdict*(folder, decidedIdentity: string; kind: StartKind;
                            heldForWindow = false; userRoot = "";
                            mounts = readMountTable();
                            enabled = ctWorkspaceTrust): StartVerdict =
  ## MAY THIS START HAPPEN NOW. Asks the ledger afresh at every call.
  if not enabled: return StartVerdict(allowed: true)
  let answer = workspaceTrust(folder, userRoot, mounts)
  let facts = StartFacts(workspace: answer.workspace,
    identityNow: (if answer.workspace.len > 0:
                    $checkoutIdentity(answer.workspace) else: ""),
    trusted: answer.trusted, unkept: answer.unkept, problem: answer.problem)
  verdictOf(facts, decidedIdentity, kind, heldForWindow)
