# runquota and reprobuild's runquota-src pin different catalogs after 50fba2d9

| field       | value |
| ----------- | ----- |
| Status      | open |
| Recorded    | 2026-12-09 |
| Kind        | KNOWN MISMATCH, Low (tracked by an entry in `ci/runquota-catalog-known-mismatch.txt`; no build or test outcome depends on it) |
| Observed in | codetracer `agents` @ `1cf74fb2d`, after the commit that moves its runquota pin to runquota `50fba2d915909966ae274adad7bdd5bb2318686c` |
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

## Exit condition

Remove the known-mismatch entry, and close this issue, in the commit that
relocks codetracer's reprobuild to a revision whose `runquota-src` is
`50fba2d9` or later: the organisation-pin relock tracked as codetracer
PR #932. `scripts/test-flake-pin-alignment.sh` then fails on the stale entry,
so it cannot outlive its reason.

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
