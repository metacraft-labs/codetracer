# runquota and reprobuild's runquota-src pin different catalogs after 50fba2d9

| field       | value |
| ----------- | ----- |
| Status      | open. The pin move was reverted the same day (see "Reverted"); runquota stays at `db54aaff872118a0829fb140f23a76d23c950e05` until reprobuild's own `runquota-src` reaches `50fba2d9` or later |
| Recorded    | 2026-12-09 |
| Kind        | DEFECT, High while the move was in (every `repro exec` at codetracer's pins failed); after the revert, the catalog-agreement finding for runquota remains |
| Observed in | codetracer `agents` @ `4a3961438d`, the commit that moved its runquota pin to runquota `50fba2d915909966ae274adad7bdd5bb2318686c` (base `1cf74fb2d`) |
| Area        | `repro.lock`, `locks/arm64-macosx.lock` and `flake.lock` (the root `runquota` input); `ci/runquota-catalog-known-mismatch.txt`; `scripts/test-flake-pin-alignment.sh`; `ci/repro-lock-catalog-agreement.sh` |

## Why the pin moved

codetracer's `repro.lock` pins reprobuild-packages
`2b0f2d99b2ec4b17f232cadf2df88bf86596c63a`.
`ci/repro-lock-catalog-agreement.sh` requires every sibling lock that names
reprobuild-packages to name that same revision. runquota `db54aaff`, the
revision codetracer pinned before, names `28243245`, so the check failed on
runquota alone. runquota `50fba2d9` moves only its reprobuild-packages pin to
`2b0f2d99` (lock-only), and the check passes with it.

## The mismatch this leaves

`scripts/test-flake-pin-alignment.sh` compares the catalog of codetracer's
runquota with the catalog of the runquota that its pinned reprobuild
(`a642e06105…`) compiles against, that reprobuild's `runquota-src`
(`db54aaff872118a0829fb140f23a76d23c950e05`, catalog `28243245`). After the
move they differ: `2b0f2d99` against `28243245`. No reprobuild revision yet
carries a `runquota-src` at or after `50fba2d9`, so this pair is recorded
in `ci/runquota-catalog-known-mismatch.txt` with this issue:

```text
50fba2d915909966ae274adad7bdd5bb2318686c db54aaff872118a0829fb140f23a76d23c950e05
```

The two catalogs differ by four commits on reprobuild-packages `agents`
(`28243245..2b0f2d99`: nim-shm-queue dropped, two nim-fork revision bumps, the
reprobuild and codetracer catalog interfaces). None of them changes a package
runquota builds.

## Reverted

The move broke codetracer's development environment, so it was reverted
with a new commit. The `ci/runquota-catalog-known-mismatch.txt` entry went
with it. The pinned reprobuild (`a642e06105…`) compiles
`repro_runquota.nim` against codetracer's runquota sibling, not against its
own `runquota-src`. At runquota `50fba2d9`, `declareExtension(…, migrations)`
takes `steps: openArray[LadderStep]`, while the pinned reprobuild's
`repro_runquota.nim` still calls the older form, so that compile fails. Every
`repro exec` at codetracer's pins then failed: the TUI build, the renderer,
the test lanes and the pre-push hook. The lock checks above all passed, and
none of them compiles anything, so none of them caught it.

The runquota move therefore belongs in the same change as a reprobuild relock
whose `runquota-src` is `50fba2d9` or later (codetracer PR #932), never on its
own. Before any pin move lands, run `repro exec` of one real build at the new
pins.

## Exit condition

Close this issue in the commit that moves codetracer's runquota together
with a reprobuild to a revision whose `runquota-src` is
`50fba2d9` or later: the organisation-pin relock tracked as codetracer
PR #932. No known-mismatch entry is needed then, because both runquota revisions
are on the same catalog.

## Follow-up: the catalog-agreement script and the root's own package

`ci/repro-lock-catalog-agreement.sh` skips the catalog package `codetracer`
only when it finds `codetracer/repro.nim` among the siblings it reads. CI runs
it from the codetracer checkout with the siblings cloned into the same parent
directory (`bash ci/repro-lock-catalog-agreement.sh repro.lock ..`), so that
file is always there and nothing fires. If the checkout sits in a directory
with another name (a worktree, a `path:` checkout, a rename), nine recorder
locks (ruby, js, beam, cairo, cardano, flow, leo, miden, move) are reported as
"uses the catalog package 'codetracer' but its lock pins no
reprobuild-packages". The script should also skip the package the root's own
`repro.lock` self-entry names. That change is not part of the pin move.
