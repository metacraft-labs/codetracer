# A plugin session drops the grant store's answer and the ledger's load problems

| field       | value |
| ----------- | ----- |
| Status      | open |
| Recorded    | 2026-12-13 |
| Kind        | DEFECT, Medium (a refused or failed write of the capability grant ledger is invisible in the session that asked for it, so `:plugins grant` reports success for a decision that was not recorded) |
| Observed in | codetracer `agents` @ `5d83489`, by reading `src/frontend/host/plugin_processes.nim` beside the grant-store fix on `claude/grant-ledger-overwrite-the9jl` (`f3fb3b9`); not measured |
| Area        | `src/frontend/host/plugin_processes.nim` (the session's start-up ledger load and sweep, `grantNow`) |
| Related     | `src/ct/launch/grant_store.nim`: since `f3fb3b9` a ledger that cannot be read in full refuses every write, with an answer that names the file |

## Expected

`updateGrantLedger` answers "" when the decision is on disk and the reason
otherwise, and that answer reaches the user who asked. A ledger the session
could not read in full is reported at start-up, which is what
`grant_store.ledgerProblemErrors` exists to do.

## Observed

These are the only product call sites that write the capability grant
ledger, and neither reports the store's answer:

- start-up: `loadGrantLedger(launcherRoot)` keeps `.ledger` and drops
  `.problems`, and the sweep of uninstalled plugins is
  `discard updateGrantLedger(launcherRoot, ...)`;
- `grantNow` (`:plugins grant <id>`) records the grant in memory, then
  `discard updateGrantLedger(p.launcherRoot, ...)`, and answers
  `granted <id> (...)` whatever the store said.

So a write the store refuses (a ledger it cannot read in full) or fails (a
full disk, a read-only directory) is silent: the grant lasts for the session
and the next session asks for consent again, with nothing to say why.

## Proposed

Add each non-empty answer to `p.problems`, say it in `grantNow`'s reply, and
add `ledgerProblemErrors(parse)` to `p.problems` at start-up. Two harness
controls digest `plugin_processes.nim` and will owe a re-grade:
`src/frontend/tui/tests/plat83-ct-lens-mutation-control.sha256` and
`src/frontend/gpui/tests/gpui-plugins-mutation-control.sha256`.

## Priority, and the risk until it is fixed

Recommended as the next task after the grant-store fix. That fix stops the
data loss, but until this one lands its refusal is invisible in a running
session. Over a ledger that cannot be read in full, `:plugins grant` still
answers `granted <id>` and the plugin runs with the grant for that session,
while nothing was recorded. Nothing tells the user that the ledger at the
named path needs repair, and the next session asks for consent again.
