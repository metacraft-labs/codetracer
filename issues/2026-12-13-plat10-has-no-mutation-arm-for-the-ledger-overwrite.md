# PLAT-10 has no mutation arm for the overwrite of an unusable ledger

| field        | value |
| ------------ | ----- |
| Status       | open |
| Recorded     | 2026-12-13 |
| Kind         | TEST GAP, Low (the regression cases exist and were graded once by hand; no harness re-grades them) |
| Observed in  | codetracer `claude/grant-ledger-overwrite-the9jl` @ `94b5347` |
| Area         | `src/frontend/viewmodel/tests/unit/run-plat10-distribution-mutations.py`, `src/ct/launch/plugin_components_test.nim` |
| Requested by | the manager's review of the grant-store fix on `claude/grant-ledger-overwrite-the9jl` |

## Observed

`f3fb3b9` made the grant store refuse to replace a ledger it cannot read in
full, and four cases in `plugin_components_test.nim` (`a2e7a06`) hold it.
Putting the overwrite back was graded once, by a throwaway script, on the
tree of `f3fb3b9`; every mutant turned the suite red:

| mutant | cases that went red |
| ------ | ------------------- |
| `updateGrantLedgerAt` writes what the load returned (lines 317-319 at `5d83489`) | unreadable, corrupted, one unusable row |
| `saveGrantLedgerTo` writes without asking | plain save |
| the predicate always allows the write | all four |
| `edit` runs before the refusal | unreadable, corrupted |

The PLAT-10 harness grades G1-G5 in the same file but none of these, so a
later change that undoes the refusal is caught only if someone repeats that
grading by hand.

## Proposed

- **G6**, on `grant_store.nim`, graded by the CLI suite above (`NIM_CLI`):
  replace the update's refusal with the three lines it replaced
  (`var current = loadGrantLedgerFrom(path).ledger`, `edit(current)`,
  `result = writeLedgerLocked(current, path)`). Killer: "a CORRUPTED ledger
  is refused, never rewritten: no unusable row is dropped", which needs no
  file mode and so grades as root too. Because-needle: a check only that
  case prints when it fails, such as
  `refusal.contains("line 2: expected four or five")`. Control: the same
  body with the refusal held in a differently named binding.
- **G7**, its twin for `saveGrantLedgerTo`. Killer: "a plain save does not
  replace an unusable ledger either"; because-needle
  `readFile(path) == corrupted`.
- Both find-texts occur exactly once in `grant_store.nim` today.
- The harness's clean control runs the whole suite, and its "an UNREADABLE
  ledger is refused" case needs file modes enforced. Run the harness as a
  non-root user, or as root with the two capabilities that bypass a file
  mode (`CAP_DAC_OVERRIDE`, `CAP_DAC_READ_SEARCH`) dropped; the suite's
  header gives the command. Otherwise the clean control goes red and the
  harness grades nothing.
