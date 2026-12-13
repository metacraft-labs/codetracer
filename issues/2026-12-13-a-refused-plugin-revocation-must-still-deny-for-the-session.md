# A refused plugin revocation must still deny the capability for the session

| field        | value |
| ------------ | ----- |
| Status       | open |
| Recorded     | 2026-12-13 |
| Kind         | REQUIREMENT, Medium, on the change that first records a plugin capability revocation from a running session (none does yet) |
| Observed in  | codetracer `claude/grant-ledger-overwrite-the9jl` @ `94b5347`, by reading `src/frontend/viewmodel/plugin_host/host.nim` and `src/frontend/host/plugin_processes.nim`; not measured |
| Area         | `src/frontend/host/plugin_processes.nim` (the `:plugins` verbs), `src/frontend/viewmodel/plugin_host/host.nim` (`revokeCapability`), `src/ct/launch/grant_store.nim` (`updateGrantLedger`) |
| Requested by | the manager's review of the grant-store fix on `claude/grant-ledger-overwrite-the9jl` |
| Related      | `issues/2026-12-13-plugin-session-drops-the-grant-stores-answer.md` |

## Observed

Since `f3fb3b9` the grant store records nothing while the ledger cannot be
read in full, a revocation included: `updateGrantLedger` answers with the
file and the problem instead.

No running session records a plugin capability revocation yet.
`PluginHost.revokeCapability` revokes in the session's own ledger, and so
denies the capability for that session, but only tests call it. `:plugins`
has no revoke verb, and `ct plugins` has only `status`. The only ledger
writes a session makes are `grantNow`'s acceptance and the start-up sweep,
and both drop the store's answer (the related issue).

## Expected

When a session revokes a capability and the store refuses to record it, the
capability stays denied for the rest of that session. The user is told that
the revocation lasts only until the session ends, because the ledger at the
named path could not be read in full.

## Proposed

The change that adds a revocation path which records to the ledger:

- revokes in the session first (`revokeCapability`), then records with
  `updateGrantLedger`, so a refused record never leaves the capability in
  force, even for one call;
- does not undo the session's revocation when the record is refused, and
  reports the store's answer;
- keeps that denial in force for the rest of the session if the session
  reads the ledger again, since the file still says what it said before;
- is tested with a revocation over an unreadable ledger: the capability is
  denied in the session, the file is unchanged, and the answer names it.
