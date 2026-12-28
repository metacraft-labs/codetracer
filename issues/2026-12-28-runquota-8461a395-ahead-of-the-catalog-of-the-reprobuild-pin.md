# runquota 8461a395 is ahead of the catalog of reprobuild's runquota-src

- Status: open until this repository's reprobuild pin has a `runquota-src` on
  the catalog of its runquota
- Recorded: 2026-12-28
- Kind: known mismatch, recorded in `ci/runquota-catalog-known-mismatch.txt`
- Area: the `runquota` pin in `repro.lock`, `locks/arm64-macosx.lock` and
  `flake.lock`; `scripts/test-flake-pin-alignment.sh`;
  `ci/repro-lock-catalog-agreement.sh`

## The two checks

`repro.lock` pins reprobuild-packages
`841891bc1a7aad621d02d7a294cd29a62d6fb1b8`, as the lock of the pinned
reprobuild (`f1c24c41522dd38686986afa07ae3935d246eb3b`) does.

`ci/repro-lock-catalog-agreement.sh` requires every sibling lock that names
reprobuild-packages to name that revision. runquota
`8d9564b7867b2e41efba14222dc88709b33806c3` names
`ce609df3475fb625807c2db5ea007e5ded61cc38`. runquota
`7b29ef2c7fae7a0dee6fb0b59186b36ae2e6b076` is the first one on `841891bc`.
There `waitForCompletion` is not GC-safe, and
`src/ct_test/certificate_content_id_native.nim` does not compile. The fix is
runquota `8461a395da7b6abeeeca3541a4f0eb281b6109a1`, the revision pinned here.

`scripts/test-flake-pin-alignment.sh` compares the catalog of this
repository's runquota with the catalog of reprobuild's own `runquota-src`.
At reprobuild `f1c24c41` that is runquota `8d9564b7`, on `ce609df3`. The two
checks cannot both pass at this reprobuild pin, so the pair is recorded.

The two catalogs are 48 commits apart. In the packages that runquota's recipe
names, nothing differs between them.

## What the pinned reprobuild compiles

reprobuild compiles `repro_runquota.nim` against the runquota sibling, and a
runquota with another API breaks every `repro exec` (the 2026-12-09 issue on
the same two pins).
At reprobuild `f1c24c41` the module compiles against runquota `8461a395`.

## Exit condition

Delete the line in `ci/runquota-catalog-known-mismatch.txt` and close this
issue in the commit that moves reprobuild to a revision whose `runquota-src`
is `8461a395` or a later one on this repository's catalog. The alignment check
fails on the recorded pair from then on.
