{
  description = "CodeTracer";

  inputs = {
    # Multi-language toolchain management.
    # All CodeTracer repos share the same nixpkgs pin via this flake to ensure
    # ABI compatibility (same glibc, libstdc++, LLDB, etc.) across dev shells.
    # See: codetracer-specs/Working-with-the-CodeTracer-Repos.md
    codetracer-toolchains.url = "github:metacraft-labs/nix-codetracer-toolchains";

    # Use the toolchains flake's nixpkgs pin. This ensures binaries built in
    # this shell are link-compatible with binaries from sibling repos that also
    # follow the same pin (e.g. codetracer-native-backend).
    nixpkgs.follows = "codetracer-toolchains/nixpkgs";
    nixpkgs-unstable.follows = "nixpkgs";

    appimage-channel.url = "github:NixOS/nixpkgs/nixos-24.11";

    flake-utils.url = "github:numtide/flake-utils";

    flake-parts = {
      url = "github:hercules-ci/flake-parts";
      inputs.nixpkgs-lib.follows = "nixpkgs";
    };

    fenix = {
      url = "github:nix-community/fenix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Fetch noir over git+https (cloning the repo) instead of GitHub's
    # tarball API.  cache.metacraft-labs.com had a stale .narinfo for
    # the GitHub-tarball form of metacraft-labs/noir@334c1ee9 with a
    # different NAR hash than what the current upstream tarball
    # actually produces; every job that re-evaluated the flake on a
    # runner that hit that cached entry failed with
    #
    #   NAR hash mismatch in input 'github:metacraft-labs/noir/334c1ee9...':
    #   expected 'sha256-gkp/0/sMp0...' but got 'sha256-sfBJqzD3...'.
    #
    # Switching the URL scheme bypasses the cached GitHub-tarball
    # narinfo entirely; ``git+https`` content-addresses the repository
    # snapshot from the actual ``git`` history rather than GitHub's
    # archive endpoint.
    #
    # A SOURCE INPUT, NOT A FLAKE — and that is the whole point of this
    # declaration.  ``nix/packages/default.nix`` builds ``nargo`` from this
    # source itself; see the ``noir`` attribute there for why.
    #
    # The short version: this input used to be ``flake = true``, and every
    # branch of ``metacraft-labs/noir`` that carries a ``flake.nix`` is legacy.
    # Measured: 50 of 63 refs have one, and all 50 are the 2023-24 lineage —
    # ``master`` (a dead 2023 mirror), ``plonky2``, three dozen traits and
    # closures branches, and ``codetracer-temp``, the newest of them, whose
    # last upstream sync is ``v1.0.0-beta.2`` (2025-02-18).  Being a flake and
    # being current were mutually exclusive, so the Nix packaging pinned the
    # product to an eighteen-month-old compiler.  That was STRUCTURAL, not an
    # oversight: the modern ``codetracer`` branch — the one whose tracer
    # emits the ``.ct`` CTFS container this product's db-backend accepts as its
    # only materialized-trace bundle — has no ``flake.nix`` and never had one.
    #
    # ``codetracer-temp``'s tracer writes the retired
    # ``trace.json`` + ``trace_metadata.json`` + ``trace_paths.json`` sidecar
    # triplet (``tooling/tracer/src/tracer_glue.rs::store_trace``), which
    # ``db_backend_record.nim`` and ``print_trace.nim`` no longer read at all.
    # Noir recording through ``ct record`` was therefore broken FOR AS LONG AS
    # THIS INPUT WAS A FLAKE.  Dropping ``flake = true`` is what let the pin
    # move to a branch that produces a trace this product can open.
    noir = {
      url = "git+https://github.com/metacraft-labs/noir.git?ref=codetracer&rev=3e8544256a971064c0f169d01a7f8ab7fbe45ba9";
      flake = false;
    };

    # The wasm recorder (`wazero`), including the Stylus replay host
    # (`wazero run -stylus`). Its package links the CTFS trace writer, so the
    # binary in the dev shells records. The trace writer follows this repo's
    # `codetracer-trace-format-nim`, as the python, ruby, js and shell recorders
    # do. Its own lock pinned a trace-format whose flake overrides an input
    # three deep, and the dev-env's Nix 2.28.5 cannot read that once develop
    # mode substitutes the wasm-recorder checkout
    # (ci/test/dev-env-sibling-overrides-lock-test.sh).
    wazero = {
      url = "github:metacraft-labs/codetracer-wasm-recorder/agents";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.codetracer-trace-format-nim.follows = "codetracer-trace-format-nim";
      flake = true;
    };

    nix-blockchain-development = {
      url = "github:metacraft-labs/nix-blockchain-development";
      inputs.nixpkgs.follows = "nixpkgs";
      # Its nixos-modules (devops-modules before e03e550) carries a reprobuild
      # input of its own, so this lock holds a second reprobuild node for it.
      # Nothing here builds that one. Do not follow the root `reprobuild` into
      # it: `inputs.nixos-modules.inputs.reprobuild.follows` is two inputs
      # deep, and the dev-env's Nix 2.28.5 cannot read it once develop mode
      # substitutes this checkout. A nested `repro exec` then fails with
      # "cannot find flake 'flake:nixos-modules'"
      # (ci/test/dev-env-sibling-overrides-lock-test.sh).
      flake = true;
    };

    # TODO: Remove this temporary Sui-only input after nix-blockchain-development
    # is updated and cached with the latest metacraft-labs/nixos-modules graph.
    # The intended composition is that all Metacraft repos share the same
    # nixos-modules input, and each repo gets nixpkgs / nixpkgs-unstable through
    # that nixos-modules flake rather than overriding nixpkgs independently.
    # Once nix-blockchain-development follows that pattern, Sui should come from
    # the regular nix-blockchain-development input.
    nix-blockchain-development-sui = {
      url = "github:metacraft-labs/nix-blockchain-development";
      inputs.nixos-modules.follows = "nix-blockchain-development/nixos-modules";
      flake = true;
    };

    codetracer-ruby-recorder = {
      url = "github:metacraft-labs/codetracer-ruby-recorder";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.codetracer-trace-format-nim.follows = "codetracer-trace-format-nim";
      inputs.codetracer-trace-format.follows = "codetracer-trace-format";
      flake = true;
    };

    codetracer-python-recorder = {
      # `/dev`, not the bare URL.  A bare `github:owner/repo` resolves the
      # repo's DEFAULT branch, and this repo's default is `stable` -- the last
      # released recorder snapshot, the same distinction spelled out for
      # `codetracer-native-recorder` below.  `nix/python.nix` reads
      # `inputs."codetracer-python-recorder".lib.python`, the single
      # declaration of the interpreter version that repo now owns
      # (`.python-version`); that output exists on `dev` and not on `stable`,
      # so the bare URL made `nix develop` fail outright with
      # `error: attribute 'python' missing`.  Every lane other than the Nix
      # lane took the recorder from a local checkout or a workspace override
      # and so never saw the disagreement.
      #
      # `/agents` while the 2026-10 trace format is integrated there: the
      # recorder that writes it (filter provenance before the first record) is
      # on `agents` and reaches `dev` with the next promotion, like `wazero`.
      #
      # The trace-format pair follows this flake's root inputs, as the ruby and
      # js recorder inputs do. Without it the recorder built here carries its
      # own nested pins, which can predate the trace-writer FFI the root pair's
      # Rust calls, so the recorder would link a Rust crate and a Nim archive
      # from different revisions. ci/test/python-recorder-follows-trace-format-pair-test.sh
      # keeps the follows in place.
      url = "github:metacraft-labs/codetracer-python-recorder/agents";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.codetracer-trace-format.follows = "codetracer-trace-format";
      inputs.codetracer-trace-format-nim.follows = "codetracer-trace-format-nim";
      flake = true;
    };

    codetracer-js-recorder = {
      # `/agents`, the recorder's agent mainline, like the other
      # codetracer-family inputs.
      url = "github:metacraft-labs/codetracer-js-recorder/agents";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.codetracer-trace-format-nim.follows = "codetracer-trace-format-nim";
      inputs.codetracer-trace-format.follows = "codetracer-trace-format";
      flake = true;
    };

    # The parity gate compiles this producer's FLIP C ABI. Pin its source
    # alongside the other sibling inputs; no additional dev shell is needed.
    codetracer-image-diff = {
      url = "github:metacraft-labs/codetracer-image-diff/agents";
      flake = false;
    };

    codetracer-shell-recorders = {
      # `/agents`, the recorder's agent mainline, like the other
      # codetracer-family inputs. cross-repo-tests.yml's shell-recorders job
      # clones the same branch when no dispatch ref is given.
      url = "github:metacraft-labs/codetracer-shell-recorders/agents";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.codetracer-trace-format-nim.follows = "codetracer-trace-format-nim";
      inputs.codetracer-trace-format.follows = "codetracer-trace-format";
      flake = true;
    };

    # runquota is this repo's OWN input, locked in flake.lock and in repro.lock
    # at the same revision (the repro-lock/flake-lock agreement gate holds the
    # two equal). It used to be `runquota.follows = "reprobuild/runquota-src"`.
    #
    # ## Why the follows edge was dropped
    #
    # reprobuild compiles a solve against ONE reprobuild-packages catalog and
    # refuses a closure that would resolve catalog interfaces from two. The
    # runquota that reprobuild's flake pins as `runquota-src` (6ff97313 at
    # reprobuild e2fe4eb9 and 33be1e9964, 98ea3e58 at the 0.2.26 release) has
    # a lock on catalog 15ceea67, while this repo's repro.lock, and
    # reprobuild's own, are on 56ffd673. Following reprobuild therefore put
    # two catalogs in codetracer's lock closure, and every refresh and
    # platform re-solve of repro.lock failed. runquota moved to 56ffd673
    # itself in aad94ad; no reprobuild revision pinned a runquota that new before 37a109c4 (below). reprobuild-pm
    # issues/2026-11-18-the-runquota-reprobuild-pins-as-runquota-src-carries-catalog-15ceea67-while-reprobuilds-own-lock-pins-29b7bb9b-or-56ffd67.md
    #
    # ## What still holds
    #
    # reprobuild is still compiled against ITS OWN `runquota-src`: nothing
    # below overrides that nested input, and
    # `ci/test/dev-env-flake-metadata-test.sh` fails if anything does. That was
    # the compile hazard the follows edge guarded against (an override of
    # reprobuild's runquota-src surfaced as `undeclared identifier:
    # 'ExtensionCellWire'` / `'LeaseFinishOutcome'` inside reprobuild).
    #
    # What this input feeds is codetracer's own use of runquota: `runquotad`
    # in the CI shells (`inputs'.runquota.packages`, nix/shells/ci-base.nix)
    # and `RUNQUOTA_SRC`, whose `runquota_process` libraries ct_test compiles.
    # The `repro` client those shells ship is still built against reprobuild's
    # runquota-src, so client and daemon can be on different runquota
    # revisions. `scripts/test-flake-pin-alignment.sh` fails when this
    # runquota and reprobuild's runquota-src are on different catalogs,
    # unless the pair is recorded in ci/runquota-catalog-known-mismatch.txt.
    #
    # Return to the follows edge once a reprobuild pin carries a runquota on
    # this repo's catalog. None does yet: this input is locked at b07b355d
    # (catalog 7559a1c9), and the `runquota-src` of reprobuild 37a109c4
    # (83d89e58) and of 0dfd6a0f (b9b280b1) are both on catalog 92100803, an
    # ancestor of 7559a1c9. `scripts/test-flake-pin-alignment.sh` reports the
    # pair until reprobuild's `runquota-src` reaches b07b355d or later, or
    # the pair is recorded in the known-mismatch file.
    #
    # It may not be BEHIND the `runquota-src` the pinned reprobuild locks
    # (`derived.runquota-src` in the org's pins/reprobuild.json): the push
    # gate compiles reprobuild against this repo's pins in develop mode, and
    # scripts/test-reprobuild-dependency-pins.sh fails a behind pin. A
    # reprobuild pin bump therefore usually moves this input (and repro.lock's
    # runquota) too. At reprobuild f1c24c41 that is runquota 8d9564b7. This
    # input is ahead of it, at 8461a395: 8d9564b7's lock is on catalog
    # ce609df3 and repro.lock here is on 841891bc, which
    # ci/repro-lock-catalog-agreement.sh refuses. 7b29ef2c is the first
    # runquota on 841891bc, and 8461a395 the first after it that ct_test
    # compiles against (its `waitForCompletion` is GC-safe again).
    runquota = {
      url = "github:metacraft-labs/runquota/agents";
      inputs.nixos-modules.follows = "nix-blockchain-development/nixos-modules";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.flake-parts.follows = "flake-parts";
      inputs.git-hooks.follows = "git-hooks-nix";
      # runquota's release shell reads Reprobuild from the org tool pins
      # through its own `metacraft-github-actions` input. Following ours keeps
      # one pin-set node in this lock, so runquota's release shell and the
      # `reprobuild` input below are held to the same pin. (runquota no longer
      # has the `release-packaging-src` input this used to point at
      # `reprobuild`; Nix warned about the override for a non-existent input.)
      inputs.metacraft-github-actions.follows = "metacraft-github-actions";
      flake = true;
    };

    reprobuild = {
      # NAMES A BRANCH, NOT A REVISION. The revision lives in flake.lock and
      # only there; this URL says WHICH LINE flake.lock is allowed to hold a
      # revision from. Moving the pin is a re-lock, never a transcribed SHA.
      #
      # ## Locked at exactly the organisation's pin
      #
      # flake.lock holds this input at the `rev` and `narHash` of
      # `pins/reprobuild.json` in the `metacraft-github-actions` revision
      # flake.lock records (the input below): the Reprobuild that CI's
      # setup-reprobuild installs and the rest of the organisation runs.
      # `scripts/check-reprobuild-matches-org-pin.sh` fails when they differ,
      # or when repro.lock / locks/*.lock name another reprobuild revision.
      # It runs in ci/lint/bash.sh and in the pre-commit and pre-push hooks.
      # Moving the pin:
      #
      #   nix flake update metacraft-github-actions
      #   rev=$(bash scripts/check-reprobuild-matches-org-pin.sh --print-rev)
      #   nix flake lock --override-input reprobuild "github:metacraft-labs/reprobuild/$rev"
      #   repro lock update reprobuild --to "$rev"
      #   bash scripts/check-reprobuild-matches-org-pin.sh
      #   just test-reprobuild-dependency-pins
      #
      # When the last step reports `runquota` BEHIND, move the `runquota`
      # input and repro.lock's runquota to the pin's `derived.runquota-src`
      # revision the same way (`--override-input runquota …`, `repro lock
      # update runquota --to …`); see the comment on `runquota` above.
      #
      # (`--override-input` records the revision in `locked` and leaves
      # `original` at `agents`, so the URL below need not change. A plain
      # `nix flake update` moves this input to the `agents` tip instead, and
      # the check then fails until the steps above are repeated.)
      #
      # It is still an input of this flake, not `builtins.getFlake` of the
      # pin, so that develop mode's `../reprobuild` sibling override (`.envrc`,
      # NIX_FLAKE_OVERRIDE_AUTO) keeps replacing it in a workspace checkout.
      #
      # ## Why `agents` and not `release/0.2.10`
      #
      # THIS REPO NOW TRACKS AN UNRELEASED REPROBUILD. That is the point, and
      # it is a deliberate trade rather than an oversight.
      #
      # Until 2026-10-15 this said `release/0.2.10`, mirroring the revision
      # metacraft-labs/nixos-modules pins for the whole org
      # (064daf5b154ea6a0758ddb2dcbcbc07685216e44). Tracking the release was
      # faithful and still failed the gate: `repro check --mode=pre-push`
      # compares every SUBSTITUTED input against the SIBLING CHECKOUT's HEAD
      # (`verifyFlakeLockAgainstSiblings`, repro_cli_support.nim:50897), and
      # the `../reprobuild` sibling every workspace here has is on `agents`,
      # 136 ahead / 7 behind that release. A faithful release pin was therefore
      # reported `flake_lock_stale` on every push, permanently.
      #
      # The repo was also already carrying both answers at once: `repro.lock`
      # records reprobuild at `f248842443e09cd` with `ref = "agents"` while
      # this file said `release/0.2.10` — two revisions of one dependency for
      # two purposes, with nothing keeping them equal. Tracking `agents` here
      # converges them.
      #
      # What was given up then: the `repro` this repo's shells shipped was not
      # the one the rest of the org ran. Locking at the org pin (above) undoes
      # that; the pin itself follows reprobuild `agents`, so a reprobuild
      # regression reaches the org and this repo together. The ONE
      # thing that must not happen as a result is a lock naming a revision
      # nobody else can obtain; `repro flake refresh-lock` already refuses to
      # record an unpublished sibling HEAD (`flakeClassifyPublication`), and
      # the revision below is on `origin/agents`.
      #
      # Why a ref and not the SHA: a URL carrying `rev=` sets `original.rev` in
      # flake.lock, and nothing may then move the node — `repro flake
      # refresh-lock` declines it by design ("the revision is the author's
      # statement and lives there"), while `repro check --mode=pre-push`
      # independently fails `flake_lock_stale` for the very same node. The two
      # halves are provably unsatisfiable together, so a commit-pinned URL
      # cannot satisfy both gates at once.
      # reprobuild's own flake takes this same shape for its `runquota-src`
      # input, whose URL names runquota's `dev` branch.
      #
      # NO `follows` ON ITS INPUTS. Reprobuild's nixpkgs, nixos-modules,
      # flake-parts and git-hooks come from reprobuild's own flake.lock, so the
      # `repro` (and `nim-fork`) these shells ship is the same derivation as
      # `nix build github:metacraft-labs/reprobuild/<pin rev>` gives. Until
      # the move onto the org pin they followed this flake's, and at reprobuild
      # 2075be95 that built /nix/store/g6bvh6jv…-reprobuild-0.2.38
      # (llclkldx….drv) where the pin builds
      # /nix/store/hxfrj6bb…-reprobuild-0.2.38 (cb85ms1q….drv): the same
      # revision, another nixpkgs, another binary than the one CI and the rest
      # of the org run. `scripts/check-reprobuild-shell-is-pin-build.sh`
      # (ci/lint/bash.sh, `just check-reprobuild-shell-is-pin-build`) fails on
      # any `follows` into this input and when the `default` or `ci` shell's
      # `reprobuild` is not the pin's drvPath and outPath.
      #
      # When relocking, move this input with `--override-input` (below), not by
      # deleting its node: a re-resolved node takes Reprobuild's nixos-modules
      # from the devops-modules tip instead of Reprobuild's own lock, and the
      # drvPath moves with it.
      #
      # This pin is also a FLOOR, not only a mirror: `repro.nim` is compiled by
      # the `repro` this resolves to, so a recipe here cannot use a DSL
      # parameter the pinned revision has not grown yet. The previous pin
      # (`3a7ef0d7`) predated `extraEnv` on `sh.nim`'s `shell()`, which the ten
      # gate actions below declare `PYTHONHASHSEED` through, and the whole file
      # failed to compile:
      #
      #   repro.nim(1766, 40) Error: type mismatch
      #     [7] extraEnv = GateEnv: ...  unknown named parameter: extraEnv
      #
      # The floor covers SIBLING recipes too. The `repro` this pins compiles
      # the `repro.nim` of every sibling codetracer's build enters with `repro
      # exec`: src/db-backend/build.rs runs `repro exec
      # ../codetracer-native-recorder -- bash ct_emulator/build_native_api.sh`.
      # When codetracer-native-recorder adopted `pinned:` (reprobuild
      # c1e518185, first in v0.2.36) while this pinned 2f7cb5db52 (0.2.31),
      # the db-backend build died with `repro.nim(169, 3) Error: undeclared
      # identifier: 'pinned'`, so the pin moved to 37a109c4 (0.2.36, the
      # fleet pin). `just test-pinned-repro-sibling-recipes`
      # (scripts/test-pinned-repro-sibling-recipes.sh) runs the PINNED repro
      # over the sibling's recipe and fails naming both.
      #
      # Nothing in CI compiles `repro.nim` on a pull request, so a pin that is
      # merely old is indistinguishable from a pin that is too old until
      # someone runs `repro build` — and in a WORKSPACE checkout that is not
      # enough either: `.envrc` sets `NIX_FLAKE_OVERRIDE_AUTO=1`, so a sibling
      # `../reprobuild` silently overrides this input and a local `repro build`
      # exercises the sibling's HEAD rather than the pin. To exercise the pin,
      # drop that one override:
      #
      #   nix develop '.?submodules=1' <other overrides> --command repro build
      #
      # (`readlink -f "$(command -v repro)"` names which one you actually got.)
      #
      # BUMPING THIS ALSO MOVES OUR NIM COMPILER. `nix/packages/default.nix`
      # takes `nim-fork` from this input's `packages.nim-fork`, and that is the
      # `nim` first on `$PATH` in every dev shell — so it compiles every Nim
      # test lane, `just build-storybook-components`, and the `repro.nim`
      # interface extraction that `just build-once` starts with. A reprobuild
      # bump therefore carries a compiler bump; re-run `just test-vm-native`,
      # `just test-vm-js` and `just build-once` after one. It is a floor here
      # too: reprobuild 0dfd6a0f is the first pin whose fork (4fda9ccd) makes
      # a plain `std/unittest` binary answer the tests entry, which `ct test`
      # needs to run this repo's own tests one by one
      # (src/ct_test/frameworks/nim_tests_entry.nim). (Deliberately a
      # single pin: a second `nim-fork-src` pin here would be two pins for one
      # thing with nothing keeping them equal — the failure mode
      # `scripts/test-flake-pin-alignment.sh` exists to catch for `runquota`.)
      url = "github:metacraft-labs/reprobuild/agents";
      # Reprobuild owns its own RunQuota source (`runquota-src`) and its input
      # parameterisation. Restating a nested URL overrides the producer's
      # locked child when this parent is updated, even if both happen to
      # match today, so none is restated here.
      flake = true;
    };

    # The organisation's tool pins (`pins/<tool>.json`), read only to say
    # which Reprobuild this repository must be locked at. A public flake with
    # no inputs, so it adds one node to the lock.
    metacraft-github-actions.url = "github:metacraft-labs/metacraft-github-actions/dev";

    # Non-flake input: the trace-format Rust workspace.  At runtime in the
    # workspace dev shell, `.envrc` overrides this with `--override-input
    # codetracer-trace-format path:../codetracer-trace-format` so changes
    # in the sibling checkout are picked up immediately.  In CI / fresh
    # nix builds without a sibling, the input fetches from GitHub.
    #
    # See codetracer-specs/Working-with-the-CodeTracer-Repos.md for the
    # sibling-detection mechanism.
    #
    # `dev`, not `main`.  This was the last metacraft-labs sibling input still
    # tracking `main`, and it broke the Nix lane outright: `src/db-backend`'s
    # `ctfs_trace_reader` calls `NimTraceReaderHandle::{refresh, event_metadata}`,
    # `{Call,Step,Value}StreamReader::from_files` and a public
    # `decode_chunk_records`, none of which exist on `main`
    # (`29b2e047`, "ci: migrate ci-reprobuild.yml to the 5-class platform
    # matrix"), so `nix build '.?submodules=1#codetracer'` died with 13 compile
    # errors in `db-backend` -- E0603 `decode_chunk_records is private`, six
    # E0599 `no function ... named from_files`, E0599 `no method named refresh`
    # / `event_metadata`, and the E0277s that follow from them.
    #
    # `dev` is where product work lands for this repo class, and every other
    # lane already used it: the workflow's sibling-clone step asks for
    # `codetracer-trace-format=dev` (`.github/workflows/codetracer.yml`), its
    # matched FFI half `codetracer-trace-format-nim` is declared `/dev` five
    # declarations below, and so is `codetracer-native-recorder`. Only this one
    # input disagreed, so only the lane that consumes flake inputs rather than
    # sibling checkouts -- the Nix lane -- could see the disagreement.
    #
    # `/agents` while the 2026-10 trace format is integrated there: the
    # writer that produces it, and the readers in this repository that refuse
    # anything older, land on `agents` together and reach `dev` with the next
    # promotion. The recorders this flake builds (the Python recorder above,
    # and those that follow `codetracer-trace-format-nim`) take the writer
    # from these two inputs.
    codetracer-trace-format = {
      url = "github:metacraft-labs/codetracer-trace-format/agents";
      flake = false;
    };

    # Needed by ``src/db-backend/build.rs`` and
    # ``codetracer_trace_writer_nim``'s build.rs to materialise
    # generated C / Nim FFI sources before the Rust crate links.  The
    # build script canonicalises ``../../../codetracer-native-recorder``
    # and ``../codetracer-trace-format-nim`` -- inside the Nix sandbox
    # we have to seed those paths from these flake inputs.  ``.envrc``
    # overrides each with a local checkout when present.
    codetracer-native-recorder = {
      # `/agents`, the recorder's agent mainline, like the other
      # codetracer-family inputs: db-backend's emulator FFI contract moves
      # with the recorder's integration work, which lands on `agents` before
      # it is promoted to `dev`, and stable is only the last released
      # recorder snapshot.
      url = "github:metacraft-labs/codetracer-native-recorder/agents";
      flake = false;
    };
    codetracer-trace-format-nim = {
      # `/agents` with `codetracer-trace-format` above, for the same reason.
      url = "github:metacraft-labs/codetracer-trace-format-nim/agents";
      # A flake, not a bare source tree. The python recorder input follows
      # this name, and the recorder's flake reads
      # `codetracer-trace-format-nim.packages.<system>.trace-writer-ffi` from
      # it, so a `flake = false` input here has no `packages` and every
      # evaluation of the recorder fails with `attribute 'packages' missing`.
      # The consumers in this repository interpolate the input as a path
      # (`${inputs.codetracer-trace-format-nim}/src`), which a flake input's
      # `outPath` still provides, and the ruby, js and shell recorders that
      # follow it read it the same way. Its own inputs are left unfollowed:
      # the writer archive is then built with the toolchain the trace-format
      # repository pins and tests, as it was when the recorder locked the
      # flake itself. ci/test/python-recorder-follows-trace-format-pair-test.sh
      # keeps this a flake.
      flake = true;
    };
    # No derivation builds from these two. Their flake.lock revisions are the
    # pins the CI sibling checkouts must name by SHA (`flake_rev` in
    # ci/test/sibling-provisioning-test.sh, FLAKE_PINNED_SIBLINGS): the native
    # CLI that ensure-ct-mcr builds imports visual-replay's CTFS visual-stream
    # reader, and native-backend provides ct-native-replay.
    codetracer-visual-replay = {
      url = "github:metacraft-labs/codetracer-visual-replay/agents";
      flake = false;
    };
    codetracer-native-backend = {
      url = "github:metacraft-labs/codetracer-native-backend/agents";
      flake = false;
    };

    # codetracer_trace_writer_nim imports both `results` and `stew/*` while
    # building the locked Python recorder. The main source input does not
    # include Git submodules, so pin the exact nim-stew revision recorded by
    # this repository's libs/nim-stew gitlink for sandboxed recorder builds.
    # It is the Metacraft fork's `codetracer` branch, the repository and
    # revision repro.lock and the workspace checkout use; the fork carries the
    # slim-system std/assertions guard the column-aware compiler needs.
    nim-stew = {
      url = "github:metacraft-labs/nim-stew/dc32244eb18e35c20145330a179de38d64867c49";
      flake = false;
    };

    # The standalone `results` package. codetracer-trace-format-nim declares
    # `requires "results"`. The `stew/results.nim` copy in the nim-stew pin
    # above is an older fork of it: its `unsafeError` constrains the value
    # type as well (`[T, E: not void]`), so `unsafeError` on a
    # `Result[void, E]` does not compile under upstream Nim 2.2, and the
    # writer uses exactly that. Every sandboxed build that compiles
    # trace-format-nim takes `results` from here. It is the Metacraft fork's
    # `codetracer` branch, the same repository repro.lock and the workspace
    # checkout use: the fork adds only a repro.nim, so the two locks name one
    # repository at one revision. Move it with `repro lock update nim-results`.
    nim-results = {
      url = "github:metacraft-labs/nim-results/codetracer";
      flake = false;
    };

    # Non-flake inputs: ct_test's incremental runner imports the
    # io-mon capture model and stackable-hooks propagation helpers at
    # compile time.  Workspace dev shells resolve these as sibling repos;
    # standalone Nix package builds need deterministic source fallbacks.
    io-mon = {
      # `/agents`, io-mon's agent mainline: the capture model ct_test imports
      # moves there before it is promoted to `dev`.
      url = "github:metacraft-labs/io-mon/agents";
      flake = false;
    };
    nim-stackable-hooks = {
      # `/agents`, the library's agent mainline, like io-mon above: the
      # revision repro.lock pins is published there before it reaches `dev`.
      url = "github:metacraft-labs/nim-stackable-hooks/agents";
      flake = false;
    };

    # Non-flake input: the shared-memory set io-mon's interpose shim and CLI
    # are built on (io-mon `config.nims`, `scripts/build_shim.sh`). io-mon no
    # longer uses nim-shm-queue (io-mon 34306f1), so that library is not an
    # input. Pinned at the revision repro.lock pins (the push gate requires
    # the two locks to agree), which is what this project's siblings build
    # against, for the monitor the Nix package ships (`ct-io-mon` in
    # nix/packages/default.nix: `ct test run`'s read-set capture). Move it
    # with `repro lock update`.
    #
    # It is ALSO a reprobuild dependency, and the push gate compiles the
    # pinned reprobuild against THIS pin in develop mode, so it may not be
    # behind the revision the pinned reprobuild's own flake.lock locks
    # (`nim-shm-gset-src`). Moving reprobuild means checking it too:
    # reprobuild 2f7cb5db52 calls `insertShardIndex`, which nim-shm-gset first
    # has at fc0c74478d, and the bump that left this input at 0b2896a blocked
    # every push. scripts/test-reprobuild-dependency-pins.sh
    # (`just test-reprobuild-dependency-pins`) enforces it.
    nim-shm-gset = {
      url = "github:metacraft-labs/nim-shm-gset/d0bef92147533b0767246dc37f0340c358c91e0d";
      flake = false;
    };

    # Non-flake input: the clispec library (nim-cli-spec, stdlib only), for
    # the `io-mon` binary. From io-mon efe6dc5 on, its command line is declared
    # with clispec (`src/io_mon/cli.nim`, and `cli_description.nim` from
    # 8b8faa8; io-mon `config.nims` resolves the library through
    # `CLI_SPEC_SRC`), so `ct-io-mon` in nix/packages/default.nix hands this to
    # io-mon's build. `ct`'s own command line is built against the
    # `libs/nim-cli-spec` submodule (config.nims), not this input; the two are
    # kept at the same revision (5817baf; `libs/nim-confutils` 7ac80e9, written
    # for 4b25b3f, passes its clispec tests against it), so io-mon and ct print
    # help and errors with the same clispec.
    # Pinned, like the two libraries above, at the revision repro.lock pins
    # (the push gate requires the two locks to agree). It may not be behind the clispec the
    # locked `io-mon` builds against (its own flake.nix pins
    # `nim-cli-spec-src`: 5380e20c at io-mon 1c1aa678), nor behind the one
    # the pinned reprobuild locks (5817bafe at reprobuild f1c24c41;
    # scripts/test-reprobuild-dependency-pins.sh checks that). Move it with
    # `repro lock update nim-cli-spec`, which moves this URL and both locks.
    nim-cli-spec = {
      url = "github:metacraft-labs/nim-cli-spec/5817bafe7289d7da947120ad818ba78c74cd2ca6";
      flake = false;
    };

    # Non-flake input: the test-certificate standard's reference library
    # (test-certificates-tools, Nim package `test_certificates`, stdlib only).
    # `ct` and `ct-test` link it for the local certificate store's prune, HEAD
    # protection and root-owner check and the native store-root resolver
    # (src/ct_test/certificate_local_store.nim,
    # certificate_store_roots_native.nim); the conformance walker for note
    # framing. config.nims reads TEST_CERTIFICATES_TOOLS_SRC after the
    # `../test-certificates-tools` sibling; the sandboxed package build and
    # the dev shell have no sibling, so they seed it from here. Pinned at the
    # `agents` head this workspace's repro.lock resolves the sibling to, moved
    # forward from 4b395de (the revision reprobuild `agents` still pins in its
    # own flake.nix). Until the v0.1.0 tag carries it.
    test-certificates-tools = {
      url = "github:metacraft-labs/test-certificates-tools/a726655886808d1062390d05c50f4fce03150eb4";
      flake = false;
    };

    # Non-flake input: the reprobuild-packages catalog. Every `uses:` name in
    # `repro.nim` that reprobuild's stdlib no longer bundles — `sqlite3`,
    # `shellcheck`, `shfmt` and `prek` so far (reprobuild
    # `MovedToReprobuildPackages`); this recipe uses the first two — is looked
    # up here as `packages/interfaces/<name>/repro.nim`, and a recipe naming a
    # moved package that the catalog lacks does not compile. Every dev shell
    # that runs `repro` on this recipe exports it as REPROBUILD_PACKAGES_ROOT
    # (`nix/shells/ci-base.nix`), because in CI nothing clones the catalog
    # beside this checkout and the `repro` this flake pins is built from a
    # store path, beside which there is no catalog either.
    #
    # THIS PIN IS THE CATALOG, IN EVERY SHELL, AND A `../reprobuild-packages`
    # SIBLING DOES NOT REPLACE IT. With REPROBUILD_PACKAGES_ROOT set, reprobuild
    # consults no other location — that is the point: one catalog every lane
    # agrees on. This comment used to say `.envrc` substitutes the sibling;
    # it does not. `.envrc`'s blanket auto-override (NIX_FLAKE_OVERRIDE_AUTO=1)
    # skips any sibling without a `flake.nix` ("has no flake.nix; skipping",
    # direnv-nix-flake-overrides d643c23), and the catalog has none
    # (reprobuild-packages 4e2fd1dc). Believing otherwise is how this pin sat
    # at 9d9176bff5c5 — a revision without `shellcheck` — from 2026-09-30, the
    # day it was introduced, until 66f365d26 (2026-10-18) moved it: the dev
    # shell could not compile the recipe, and a workspace with a newer
    # sibling saw no sign of it (codetracer-pm issues/2026-10-13-the-
    # codetracer-dev-shell-pins-a-package-catalog-that-predates-shellcheck-
    # and-suppresses-the-sibling-that-has-it.md).
    #
    # So drift is prevented by a check, not by a fallback:
    # `scripts/test-reprobuild-catalog-coverage.sh` (`just
    # test-reprobuild-catalog-coverage`; run in `ci/lint/bash.sh` against
    # these real pins, and in `just test`) fails when any `uses:` name, on any
    # platform branch, resolves neither here nor in the stdlib nor in a
    # workspace producer, and when this revision and repro.lock's
    # `reprobuild-packages` revision differ. Move both together.
    #
    # PINNED BY REVISION, NOT BY BRANCH, at the catalog's `agents` tip: the
    # revision a full `repro lock refresh` records. The workspace shell points
    # REPROBUILD_PACKAGES_ROOT at the `../reprobuild-packages` checkout, which
    # sits on `agents`, and the refresh writes that checkout's HEAD into
    # repro.lock; a flake pin at any other revision then differs from repro.lock
    # and fails the check above. Move it with `repro lock update
    # reprobuild-packages --to <rev>`, which moves both. When the catalog's
    # `agents` moves, the next refresh moves repro.lock and this pin follows.
    #
    # reprobuild's own `repro.lock` records this catalog the same way, so it
    # names the catalog tip of its own refresh, which can trail this pin; it is
    # not a revision this repo inherits. The `runquota-package-catalog` node in
    # flake.lock (4e2fd1dcabf8) is no statement about this pin either: it is
    # runquota's input, and that revision lacks the `rustup` and `tree-sitter`
    # contributions `repro.nim` imports.
    #
    # `dev` cannot supply this pin: `shellcheck`, `shfmt` and `prek` left
    # reprobuild's stdlib, so a recipe that `uses:` them needs their
    # `packages/interfaces/<pkg>/repro.nim` from this catalog, and those
    # interfaces were added on the catalog's `agents` branch (5cb3f71026c5,
    # 2026-09-30) and have never been promoted to `dev`, whose tip has not
    # moved since 2026-09-29.
    reprobuild-packages = {
      url = "github:metacraft-labs/reprobuild-packages/841891bc1a7aad621d02d7a294cd29a62d6fb1b8";
      flake = false;
    };

    # Non-flake input: the metacraft-labs/langserver fork (a.k.a. nim-langserver),
    # branch `codetracer`.  Carries patches on top of upstream nim-lang/langserver
    # that the CodeTracer GUI depends on — currently `nim/traceExpandMacro`
    # (M11) and `nim/traceStaticBlock` (CTFS-M-StaticBlockTrace) LSP commands.
    # The overlay in `perSystem` substitutes nixpkgs' `nimlangserver` src with
    # this revision, so a stock `nix develop` ships our patched binary.
    #
    # `.envrc` can override with `--override-input nim-langserver path:../nim-langserver`
    # to consume a local sibling checkout during development.
    nim-langserver = {
      url = "github:metacraft-labs/langserver?ref=codetracer";
      flake = false;
    };

    # Non-flake inputs: the IsoNim view-layer used by the GUI, plus its
    # support libraries.  ``nim.cfg`` carries
    # ``path:"../isonim/src"`` / ``isonim-tui`` / ``isonim-gpui`` /
    # ``nim-everywhere`` / ``nim-termctl`` / ``nim-pty`` so local dev
    # shells pick up sibling checkouts; in CI / fresh ``nix build``
    # invocations we need deterministic sources for these to resolve
    # ``import isonim/web/web_renderer``, ``import nim_everywhere/platform``
    # etc. when building ``ui.js`` and the other Nim derivations.
    #
    # ``.envrc`` can override each with
    # ``--override-input isonim path:../isonim`` for local development.
    isonim = {
      url = "github:metacraft-labs/isonim/agents";
      flake = false;
    };
    # Facebook's Yoga, which ``isonim`` vendors as a GIT SUBMODULE at
    # ``src/isonim/layout/yoga`` and ``src/isonim/layout/yoga_bindings.nim``
    # compiles directly with ``{.compile.}`` -- 40-odd ``.cpp`` files, no
    # separate build step.
    #
    # WHY IT IS A SEPARATE INPUT.  The ``isonim`` input above is a ``github:``
    # url, which nix fetches as a TARBALL, and a tarball carries no submodule
    # content.  So ``$ISONIM_STAGE/isonim/src/isonim/layout/yoga`` is EMPTY in
    # the sandbox, and the first derivation to compile anything that touches
    # isonim's layout dies with
    #
    #   yoga_bindings.nim(20, 10) Error: cannot find:
    #     .../src/isonim/layout/yoga/yoga/YGConfig.cpp
    #
    # measured on 2026-09-06 while packaging ``codetracer-tui`` (CTUI-12).
    # Nothing hit it before because the JS-target derivations never reach the
    # C++ branch.  This is the same prerequisite CTUI-0 recorded for a
    # workspace checkout, where ``just tui-prereqs`` answers it with
    # ``git submodule update --init``.
    #
    # PINNED BY SHA, ON PURPOSE, and the sha is isonim's own gitlink:
    #   git -C isonim ls-tree <isonim-rev> src/isonim/layout/yoga
    # reports 3acb6cca at both the revision ``flake.lock`` pins for ``isonim``
    # (9936c544) and at the current ``dev`` tip (2a24d954).  A floating ref
    # would let this input and isonim's submodule disagree about which Yoga is
    # being compiled, with nothing to notice it: a tarball carries no gitlink,
    # so no build-time check can compare them.  When isonim bumps its
    # submodule, bump this line in the same change, and re-read the sha with
    # the command above rather than from memory.
    #
    # The alternative -- refetching ``isonim`` itself as
    # ``git+https://...?ref=dev&submodules=1`` -- was rejected here because it
    # would MOVE the isonim pin (9936c544 -> dev tip) for every derivation that
    # consumes it, which is a content change that has nothing to do with
    # packaging the TUI.
    isonim-yoga = {
      url = "github:facebook/yoga/3acb6cca429736a15e8634fbb3823003a9fe3a3d";
      flake = false;
    };
    isonim-tui = {
      url = "github:metacraft-labs/isonim-tui/agents";
      flake = false;
    };
    isonim-gpui = {
      url = "github:metacraft-labs/isonim-gpui/agents";
      flake = false;
    };
    # The zgui front-end's renderer (`codetracer-zgui`, src/frontend/zgui/).
    # A FLAKE input, unlike its renderer siblings, because isonim-zgui's own
    # flake builds its Rust shim (`packages.<system>.shim`, cargo hashes and
    # all), and `codetracer-zgui` links that package rather than a second
    # copy of its recipe. Its nixpkgs follows ours so the shim and the Nim
    # binary that loads it share one C library (the reason `just build-zgui`
    # builds the shim in this repository's shell, not in isonim-zgui's). Pinned
    # by revision: its `agents` branch moves, and the shim's ABI with it.
    isonim-zgui = {
      url = "github:metacraft-labs/isonim-zgui/62b2671c01c48bdd69291fdf198bfdbcbaa2bbfe";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nim-everywhere = {
      url = "github:metacraft-labs/nim-everywhere/agents";
      flake = false;
    };
    nim-termctl = {
      url = "github:metacraft-labs/nim-termctl/agents";
      flake = false;
    };
    nim-pty = {
      url = "github:metacraft-labs/nim-pty/agents";
      flake = false;
    };
    nim-acp = {
      url = "github:metacraft-labs/nim-acp/agents";
      flake = false;
    };
    nim-agent-harbor = {
      url = "github:metacraft-labs/nim-agent-harbor/dev";
      flake = false;
    };
    nim-agents = {
      url = "github:metacraft-labs/nim-agents/agents";
      flake = false;
    };
    # The agent-harbor ViewModels the terminal front-end imports
    # (`headless_app/session_tabs.nim` -> `agent_harbor/progress_pie`), staged
    # beside the other siblings by `prepareIsonimSiblings`. Locked at the
    # revision repro.lock pins.
    nim-agents-isonim-viewmodels = {
      url = "github:metacraft-labs/nim-agents-isonim-viewmodels/agents";
      flake = false;
    };

    # Pre-commit hooks
    git-hooks-nix.url = "github:cachix/git-hooks.nix";
  };

  # outputs = {
  #   nixpkgs,
  #   flake-utils,
  # }: let
  #   system = "x86_64-linux";
  #   pkgs = import nixpkgs {
  #     inherit system;
  #     overlays = [(import ./overlay.nix)];

  #     config = {
  #       permittedInsecurePackages = [
  #         "electron-13.6.9"
  #       ];
  #       # allowUnfree = true;
  #     };
  #   };
  #   # node2nixOutput = import ./src { inherit pkgs   system; };
  #   # nodeDeps = node2nixOutput.nodeDependencies;
  # in {
  #   # pkgs.overlays = [ (import ./overlay.nix) ];
  #   devShell."${system}" = import ./shell.nix {inherit pkgs;};
  # };

  outputs =
    inputs@{
      nixpkgs,
      nixpkgs-unstable,
      flake-parts,
      fenix,
      ...
    }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "x86_64-darwin"
        "aarch64-darwin"
      ];
      imports = [
        ./nix/shells
        ./nix/packages
        inputs.git-hooks-nix.flakeModule
      ];

      # NixOS module for CodeTracer with BPF process monitoring.
      # Usage in configuration.nix:
      #   imports = [ codetracer.nixosModules.default ];
      #   programs.codetracer.enable = true;
      #   users.users.myuser.extraGroups = [ "codetracer-bpf" ];
      flake.nixosModules.default = ./nix/packages/codetracer-appimage/nixos-module.nix;

      # NixOS module for developer builds: passwordless setcap on the ct binary.
      # Usage in your NixOS configuration (e.g. ~/dotfiles):
      #   imports = [ codetracer.nixosModules.developer-bpf ];
      #   programs.codetracer.developer-bpf = {
      #     enable = true;
      #     user = "myuser";
      #     repoPath = "/home/myuser/metacraft/codetracer";
      #   };
      flake.nixosModules.developer-bpf = ./nix/modules/developer-bpf.nix;

      perSystem =
        { system, config, ... }:
        {
          _module.args.pkgs = import nixpkgs {
            inherit system;
            config = {
              # Added for tup, which nixpkgs marked broken although it was not.
              # tup is gone from this repo; whether another package still needs
              # the permit has not been measured, so it is left in place.
              allowBroken = true;
              # NOTE: `permittedInsecurePackages = [ "electron-24.8.6" ]` used to
              # sit here (and in the `nixpkgs-unstable` import below). It was
              # dead: this flake's pinned nixpkgs
              # (687f05a9184cad4eaf905c48b63649e3a86f5433) exposes electron
              # attributes 37 through 41 and `electron` = 41.3.0 — there is no
              # `electron_24` for the permit to apply to, so nothing in any
              # evaluation was ever unblocked by it. Measured, not assumed:
              #
              #   nix eval --raw ... (attrNames matching ^electron)
              #   -> electron = 41.3.0, electron_37..electron_41, no electron_24.
              #
              # A standing permit for an insecure package is worse than useless
              # when the package is absent: it reads as "we knowingly ship a
              # 2023 Chromium" to anyone auditing the flake, and it would
              # silently start applying if a future nixpkgs bump reintroduced
              # the attribute.
            };
            overlays = [
              # crates.io's API host now answers 403 to every `curl/*`
              # User-Agent, which is exactly what `pkgs.fetchurl` sends, so
              # `importCargoLock` could not fetch a single Rust crate source
              # and `nix build .#backend-manager` / `.#codetracer` could not
              # start. This routes those fetches at `static.crates.io`, the
              # same substitution nixpkgs made upstream and which our pin
              # predates. Output paths are unchanged; see the file for the
              # measurement and for who owns the durable fix.
              (import ./nix/overlays/crates-io-download-url.nix)

              # Substitute nixpkgs' upstream `nimlangserver` source with our
              # metacraft-labs/langserver fork (branch `codetracer`), so the
              # binary in the dev shell carries the `nim/traceExpandMacro`
              # and `nim/traceStaticBlock` LSP commands the CodeTracer GUI
              # depends on.
              #
              # Nixpkgs' `nimlangserver` derivation computes
              # `meta = final.src.meta // { ... }` inside the
              # `buildNimPackage` fix-point — so a raw flake-input path
              # (which lacks a `.meta` attribute, unlike the
              # `fetchFromGitHub` output it replaces) breaks the inner
              # evaluation BEFORE `overrideAttrs` has a chance to fix up
              # the final meta.  We therefore decorate the source with an
              # empty `meta` via the `//` operator so the inner lookup
              # succeeds; the final meta is overridden a second time at the
              # outer derivation level (where `overrideAttrs` does run).
              (_final: prev: {
                nimlangserver = prev.nimlangserver.overrideAttrs (old: {
                  version = "${prev.nimlangserver.version}-metacraft-codetracer";
                  src = inputs.nim-langserver // {
                    meta = { };
                  };
                  meta = (old.meta or { }) // {
                    description = "Nim language server (metacraft-labs/langserver, branch codetracer)";
                    homepage = "https://github.com/metacraft-labs/langserver";
                  };
                });
              })
            ];
          };

          _module.args.unstablePkgs = import nixpkgs-unstable {
            inherit system;
            # No `config` opinion: the `permittedInsecurePackages` entry that
            # used to live here named `electron-24.8.6`, which this revision of
            # nixpkgs does not contain. See the note on the `nixpkgs` import
            # above.
            # `nixpkgs-unstable` `follows` `nixpkgs`, so this set is the same
            # revision and carries the same 403 on every crate download. It gets
            # the same overlay rather than being left as the one package set in
            # this flake that still cannot fetch a crate.
            overlays = [ (import ./nix/overlays/crates-io-download-url.nix) ];
          };

          # Pre-commit hooks configuration
          pre-commit.settings = import ./nix/pre-commit.nix {
            pkgs = import nixpkgs {
              inherit system;
              overlays = [ (import ./nix/overlays/crates-io-download-url.nix) ];
            };
            rustPkgs = config.packages;
          };

          # Disable pre-commit checks during nix flake check because the Rust
          # hooks need git submodules which aren't available in the Nix sandbox.
          # The hooks still work in the dev shell and during actual git commits.
          pre-commit.check.enable = false;
        };
    };
}
