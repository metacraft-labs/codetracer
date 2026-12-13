# A grant ledger row this build cannot parse blocks every write

| field        | value |
| ------------ | ----- |
| Status       | open |
| Recorded     | 2026-12-13 |
| Kind         | LIMITATION, Low (it fails closed: while such a row is in the ledger, this build records no grant and no revocation for any plugin; nothing is lost) |
| Observed in  | codetracer `claude/grant-ledger-overwrite-the9jl` @ `94b5347`: the case "one unusable row is enough: the update refuses rather than drop it" in `src/ct/launch/plugin_components_test.nim` |
| Area         | `src/common/plugin_model/grant_ledger.nim` (`LedgerParse`, `parseLedger`, `render`), `src/ct/launch/grant_store.nim` (`unusableLedgerRefusal`) |
| Requested by | the manager's review of the grant-store fix on `claude/grant-ledger-overwrite-the9jl`: the refusal stays, and carrying such rows is this follow-up |
| Related      | `issues/2026-12-13-plugin-session-drops-the-grant-stores-answer.md`: a refusal is not shown in a running session yet |

## Observed

`parseLedger` is total: a row it cannot parse becomes a problem naming its
line, and the row's text is dropped. `render` writes only the parsed entries,
so a rewrite would erase every such row. Since `f3fb3b9` the grant store
therefore refuses every write while the load reports any problem.

That refusal is deliberate and stays: it is the fail-closed choice. Its cost
falls on one ordinary case, not only on corruption. A newer build that knows
a capability this one does not writes rows this one cannot parse, such as
the tab-separated `revoke demo-plugin net:raw ...` in the test above. From
then on, this build cannot record any decision, for any plugin, until that
row is gone.

## Expected

A row this build cannot parse survives a rewrite unchanged and in its place,
so this build can record its own decisions beside a newer build's.

## Proposed

- Keep the raw text and position of each unusable row in the parse result,
  and have `render` write those rows back byte for byte, in place, ahead of
  the rows this build appends. Order matters because the last entry wins: a
  newer build must read its own rows in the order it wrote them.
- Rows carried this way come only from the file and go back exactly as
  read, so `render`'s argument for needing no encoder (every entry came
  through `record`) still holds for every row this build creates.
- Then narrow `unusableLedgerRefusal` to what carrying cannot fix: a file
  that could not be read at all. Whether a malformed row, not merely an
  unknown one, is carried too belongs to this follow-up: carrying keeps it
  for a repair, refusing keeps the user's attention on it.
- Tests: an update over a ledger holding an unknown-capability row keeps
  that row byte for byte and in place, and appends its own; the
  unreadable-file case still refuses.
- `grant_ledger.nim` and `grant_store.nim` are both digested by
  `src/frontend/viewmodel/tests/unit/plat10-distribution-mutation-control.sha256`,
  so the change owes a PLAT-10 re-grade.
