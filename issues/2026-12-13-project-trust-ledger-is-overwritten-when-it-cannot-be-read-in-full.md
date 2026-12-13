# The project trust ledger is overwritten when it cannot be read in full

| field       | value |
| ----------- | ----- |
| Status      | open |
| Recorded    | 2026-12-13 |
| Kind        | DEFECT, Medium (every executable-tier grant and revocation in the ledger is lost; it fails closed, because project trust has no acceptance step that grants what is undecided, but each checkout's decisions are gone for good) |
| Observed in | codetracer `agents` @ `5d83489`, by reading `src/ct/launch/project_trust_store.nim` beside the grant-store fix on `claude/grant-ledger-overwrite-the9jl` (`f3fb3b9`); not measured |
| Area        | `src/ct/launch/project_trust_store.nim` (`updateProjectTrustAt`, `saveProjectTrustTo`) |
| Related     | `src/ct/launch/grant_store.nim` (`unusableLedgerRefusal`): the same defect in the plugin capability grant ledger, fixed in `f3fb3b9` |

## Expected

A write never replaces a ledger it could not read in full. When the file
cannot be read, or holds a row this build cannot parse, the write records
nothing, leaves the file as it was, and answers with the file and the
problem — what `grant_store.nim` now does for the capability grant ledger,
for the reasons its header gives.

## Observed

`updateProjectTrustAt` is the grant store's read-modify-write as it was
before `f3fb3b9`, line for line:

    withGrantLedgerLock(path):
      var current = loadProjectTrustFrom(path).ledger
      edit(current)
      result = writeTrustLocked(current, path)

`loadProjectTrustFrom` answers an EMPTY ledger plus a problem for a file it
cannot read, and only the rows that parsed for a corrupted one. The update
edits that and renames it over the file, and renaming needs the directory to
be writable, not the file, so a mode that stops the read does not stop the
write. Every trust decision the update could not read is replaced by the one
row it added, and the answer is "". `saveProjectTrustTo` replaces the file
with the caller's value without looking at it.

## Proposed

The grant store's shape: under the lock, refuse unless the load of the file
on disk reported no problem, without calling `edit`, and ask the same
question in `saveProjectTrustTo`. The grant store's predicate builds its
message for the grant ledger; if it took the ledger's name and its problems
as arguments, both stores could share it. `project_executable_tier_test.nim`
gains the cases `plugin_components_test.nim` gained in `a2e7a06`, and the
PLAT-13 harness's control (`plat13-executable-mutation-control.sha256`) owes a
re-grade for `project_trust_store.nim`.
