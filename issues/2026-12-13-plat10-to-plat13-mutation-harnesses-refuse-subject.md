# The PLAT-10 to PLAT-13 mutation harnesses refuse `--subject` and `--owed`

| field       | value |
| ----------- | ----- |
| Status      | open |
| Recorded    | 2026-12-13 |
| Kind        | DEFECT, Medium (the supported way to pay one drift-ledger line, `ci/test/mutation-regrade-subject.py`, cannot re-grade these four harnesses; a re-grade has to name its arms by hand) |
| Observed in | codetracer `claude/grant-ledger-overwrite-the9jl` @ `c7c8dc0` (`agents` @ `37f86891c` plus the grant-store fix): `python3 src/frontend/viewmodel/tests/unit/run-plat10-distribution-mutations.py --subject src/ct/launch/grant_store.nim` |
| Area        | `ci/lib/harness_guard.py` (the `--subject` / `--owed` rewrite); the `known_flags` of the PLAT-10, PLAT-11, PLAT-12 and PLAT-13 harnesses (`src/frontend/viewmodel/tests/unit/run-plat1[0-3]-*-mutations.py`) |
| Related     | `ci/test/mutation-regrade-subject.py`; `ci/test/harness-argument-refusal.sh` |

## Observed

```text
--subject src/ct/launch/grant_store.nim -> --only=G1,G4,G5,G2,G3
unknown argument(s): ['--only=G1,G4,G5,G2,G3']; accepted flags: ['--needle-scan', '--record-control-hashes']
```

Exit 2, before anything is touched. The guard rewrites `--subject <path>`
(and `--owed`) into `--only=<ids>` before the harness reads its arguments.
These four harnesses select arms by bare ids, and their own flag check
accepts only `--needle-scan` and `--record-control-hashes` (PLAT-12 also
`--explain`), so they refuse the rewritten run. By reading:
`mutation-regrade-subject.py` grades with `--subject`, so it is refused the
same way for these four. PLAT-17 and PLAT-18 list `--only`, so their flag
check accepts the rewritten run.

The arms themselves grade when named: `... G1 G2 G3 G4 G5` exited 0 in 358 s
on the same tree, with all five killed.

## Expected

`--subject` and `--owed` select the arms a ledger line owes in every harness
the drift ledger names, as the guard's own description says, so a ledger
line can be paid through `mutation-regrade-subject.py`.

## Proposed

Have these four harnesses read `--only=<ids>` as PLAT-17 and PLAT-18 do, or
have the guard rewrite to bare ids for a harness that takes them. A
`--subject` case per harness in `ci/test/harness-argument-refusal.sh` would
hold it.
