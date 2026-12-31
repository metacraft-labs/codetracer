# Heavy cargo and Playwright commands take a lease from the host's shared
# RunQuota budget, and run at the width they are granted instead of assuming
# every core is theirs. The prefixes are plain strings that name
# scripts/runquota-bridge.sh, which probes for RunQuota when it runs, so
# loading this file costs nothing.
#
#   rqt   two leases, for `cargo nextest run` and `cargo test`: the compile
#         under `runquota jobserver` (cargo and rustc follow its tokens;
#         nextest's own -j is only the number of tests at once), then the
#         tests under a fixed-width `runquota run` that sets
#         NEXTEST_TEST_THREADS / RUST_TEST_THREADS from the grant and caps an
#         explicit -j
#   rq1   `runquota run --width 1 --`  a command pinned to one worker
#                                  (playwright --workers=$CODETRACER_TEST_WORKERS, default 1)
#   rqj   `runquota jobserver --`  tools that follow a make jobserver
#                                  (cargo build)
#
# Where RunQuota is not installed (or lacks the verb), or no daemon answers,
# the command runs exactly as it did without a prefix. The person running a
# recipe controls it through RQ: unset is automatic, `RQ=` turns the bridge
# off, and any other value replaces the prefix, for example
# `RQ="runquota run --width 2 --" just test-rust`. Put the prefix after any
# VAR=value words and in front of the program. Its exit status and standard
# output are the command's own. `just test-runquota-bridge` checks that the
# recipes below still carry it.
rqt := '"' + justfile_directory() + '/scripts/runquota-bridge.sh" test --'
rq1 := '"' + justfile_directory() + '/scripts/runquota-bridge.sh" run --width 1 --'
rqj := '"' + justfile_directory() + '/scripts/runquota-bridge.sh" jobserver --'

build:
  bash scripts/build.sh

build-once:
  bash scripts/build-once.sh

# Capture a Bash-only dev environment with a guard before Nix's assignments.
[positional-arguments]
capture-dev-env output *nix_args:
  bash scripts/capture-dev-env.sh "$@"

# The cargo and Playwright commands of `test-rust`, `test-e2e` and
# `dev-tools-test-e2e` run under a RunQuota lease. Runs the real recipes with
# stand-in cargo/npx tools against a private `runquotad` and checks the peak
# concurrency stays within its budget; `--mutate` deletes the prefixes and
# `--mutate-plain-run` puts the test recipes back on one plain `runquota run`
# lease, and each expects the check to fail. Needs `runquota` and `runquotad`
# on PATH.
[positional-arguments]
test-runquota-bridge *args:
  bash ci/test/runquota-bridge-test.sh "$@"

# Real Nix installer, linked worktrees, local checker and publication gate.
test-nix-git-hooks:
  bash ci/test/nix-git-hooks-test.sh

# Real Nix installer: concurrent shell entries into one repository all succeed.
test-nix-git-hooks-concurrent:
  bash ci/test/nix-git-hooks-concurrent-entry-test.sh

# Host integration: real Nix capture, clean Bash/zsh consumers, atomic failure.
[positional-arguments]
test-captured-dev-env *args:
  bash scripts/test-captured-dev-env.sh "$@"

# Host integration: the reprobuild dev env exports CODETRACER_BUILD_DIR, not CODETRACER_PREFIX.
test-repro-dev-env:
  bash scripts/test-repro-dev-env.sh

# Install the commit/push checks nix/pre-commit.nix declares on a host WITHOUT
# the Nix dev shell -- native Windows is the case it exists for. The Nix shell
# installs its own leg on entry; this one runs the same hooks through the
# pre-commit framework from PATH. env.ps1 calls it; see the script's header.
install-portable-git-hooks:
  bash ci/dev/install-portable-git-hooks.sh

# Which of those checks this host can actually run, hook by hook, and the
# command that installs whatever is missing. A missing tool fails the commit
# that needs it; this says so before the commit does.
portable-pre-commit-doctor:
  python3 ci/dev/portable-pre-commit.py doctor

# Assert that `just build` is `just build-once` plus watchers, and nothing
# else. Executes BOTH scripts under a PATH of recording stubs (webpack,
# livereload, repro, runquotad, nix, uname) and compares the resulting command
# traces: same host branch, same steps in the same order,
# and — the assertion that catches issue #599 — no webpack invocation ordered
# before the first repro invocation. Builds nothing, needs no toolchain,
# runs in seconds. See the header of scripts/test-build-alignment.sh.
test-build-alignment:
  bash scripts/test-build-alignment.sh

# Compile a tiny real Nim fixture and exercise compiler-aware GPUI freshness.
test-build-freshness:
  bash ci/test/build-freshness-test.sh

# Exercise the GPUI shim's stamp and the binary/shim pair gate over real
# compiled fixtures, and the macOS capture lane's refusals through the lane.
test-plat37-shim-gate:
  bash ci/test/plat37-shim-gate-test.sh

# Run the five GPUI lanes that stage a shim at the live path against a sandbox
# fixture, and assert that cargo's hardlinked output survives each of them.
test-gpui-shim-staging:
  bash ci/test/gpui-shim-staging-test.sh

# Assert that entering the dev shell from ANOTHER git repository writes nothing
# there (no node_modules link, no hook config, no git hooks), and that entered
# from inside this repository it still prepares this repository's top level.
# Runs `nix develop`, so it is slow and not part of the in-shell suites. See the
# header of ci/test/dev-shell-writes-nothing-elsewhere-test.sh.
test-dev-shell-writes-nothing-elsewhere:
  bash ci/test/dev-shell-writes-nothing-elsewhere-test.sh

# Assert that a Rust crate built with plain `cargo test` in the dev shell,
# outside this checkout, unwinds its panics (on macOS the shell's `cc` is GCC,
# which drops the unwind index). Runs `nix develop`, so it is slow and not part
# of the in-shell suites. See the header of ci/test/dev-shell-rust-unwinds-test.sh.
test-dev-shell-rust-unwinds:
  bash ci/test/dev-shell-rust-unwinds-test.sh

# Assert that in the default and the `ci` dev shell PYTHONPATH carries
# site-packages of the declared Python minor version only, so the pinned
# interpreter imports no package built for another one. Runs `nix develop`, so
# it is slow and not part of the in-shell suites. See the header of
# ci/test/dev-shell-pythonpath-test.sh.
test-dev-shell-pythonpath:
  bash ci/test/dev-shell-pythonpath-test.sh

# Assert that the default dev shell builds with the Python recorder flake's own
# trace-format-nim pinned before the writer FFI the root pair's Rust calls, so
# the recorder links a writer from the same pair as its Rust. Runs `nix build`
# of the shell, so it is slow and not part of the in-shell suites. See the
# header of ci/test/dev-shell-python-recorder-ffi-pair-test.sh.
test-dev-shell-python-recorder-ffi-pair:
  bash ci/test/dev-shell-python-recorder-ffi-pair-test.sh

# Assert that the `codex-acp` the default dev shell puts on PATH starts and
# answers an ACP `initialize`, i.e. that it finds its libssl/libcrypto. Runs
# `nix develop`, so it is slow and not part of the in-shell suites. See the
# header of ci/test/dev-shell-codex-acp-test.sh.
test-dev-shell-codex-acp:
  bash ci/test/dev-shell-codex-acp-test.sh

# Assert that build-once.sh sources the cached dev-shell profile (and so runs
# its shellHook) inside this repository, not in the directory it is invoked
# from. Runs the real script against a stub profile; no toolchain, a second.
# See the header of scripts/test-build-once-profile-cwd.sh.
test-build-once-profile-cwd:
  bash scripts/test-build-once-profile-cwd.sh

# no_tup_left: nothing in the repository builds with, installs or
# invokes tup. Pure bash and git; also runs in the `lint-bash` job.
test-no-tup-left:
  bash ci/test/no-tup-left.sh

# products_parity: the output tree of a clean build (the dev shell's
# CODETRACER_BUILD_DIR, or --out-root DIR) holds every product the last tup build
# produced (ci/build/linux-products-baseline.txt). Run `just build-once` first.
test-products-parity *args:
  bash ci/test/products-parity.sh {{args}}

# Failed builds must not leave stale or partial renderer bundles runnable.
test-build-once-failed-bundle:
  bash scripts/test-build-once-failed-bundle.sh

# The Apple-arm build binds its native solve and never rewrites the Linux lock.
test-build-once-platform-lock:
  bash scripts/test-build-once-platform-lock.sh

# A local build clones the private siblings at flake.lock's revisions.
test-provision-flake-only-siblings:
  bash ci/test/provision-flake-only-siblings-test.sh

# Do the two committed solve files name the same source? A `packages` set may
# differ between platforms; a dependency revision may not. Answers in a second
# and builds nothing.
check-platform-lock-pins:
  bash scripts/check-platform-lock-pins.sh

# The arms of that check, the refusals included -- and the two cases that must
# NOT refuse, a foreign `platform`/`packages` and a differing `self` pin.
test-check-platform-lock-pins:
  bash scripts/test-check-platform-lock-pins.sh

# build-once uses the sibling reprobuild build only while it is fresh and
# carries the flake's pinned revision, and names the repro it runs.
test-build-once-repro-selection:
  bash scripts/test-build-once-repro-selection.sh

# Two concurrent build-once runs share the host's one RunQuota daemon: the
# script starts no private daemon. Needs `runquota` and `runquotad`.
test-build-once-shared-runquota-daemon:
  bash scripts/test-build-once-shared-runquota-daemon.sh

# Assert this repo's `runquota` flake pin equals the `runquota-src` revision
# its pinned `reprobuild` locks. `runquota.follows = "reprobuild/runquota-src"`
# derives that input from reprobuild; a half-refreshed lock can still retain
# old dependency nodes and break `nix develop` with an `undeclared
# identifier` inside reprobuild's own sources, minutes in and attributed to
# the wrong repo. Reads two flake.lock files; no toolchain, under a second.
# Skips LOUDLY (never silently passes) when the sibling reprobuild checkout it
# must read is absent; CT_FLAKE_PIN_ALIGNMENT_STRICT=1 makes that a failure.
# See the header of scripts/test-flake-pin-alignment.sh.
test-flake-pin-alignment:
  bash scripts/test-flake-pin-alignment.sh

# Assert flake.lock's `reprobuild` node is the organisation's pin (rev and
# narHash of `pins/reprobuild.json` at the metacraft-github-actions revision
# flake.lock records) and that repro.lock and locks/*.lock name the same rev.
# `--print-rev` prints the pin's rev for a relock (see flake.nix). Also runs in
# ci/lint/bash.sh and in the pre-commit and pre-push hooks.
check-reprobuild-matches-org-pin *args:
  bash scripts/check-reprobuild-matches-org-pin.sh {{args}}

# Assert the `repro` the dev shells (`default`, `ci`) ship is the organisation
# pin's own build: the drvPath and outPath of `packages.<system>.<attrs.repro>`
# of the Reprobuild `pins/reprobuild.json` names, with no `follows` from this
# flake into Reprobuild's inputs. Evaluates, builds nothing. Also runs in
# ci/lint/bash.sh.
check-reprobuild-shell-is-pin-build *args:
  bash scripts/check-reprobuild-shell-is-pin-build.sh {{args}}

# Assert every sibling `repro.lock` shares with the pinned `reprobuild` (same
# repository as a root input of that reprobuild's flake.lock or an entry of its
# repro.lock) is pinned here at reprobuild's revision or a descendant of it.
# The pre-push gate compiles reprobuild against THIS repo's pins in develop
# mode, so a reprobuild bump that leaves one behind (nim-shm-gset at the 0.2.31
# bump: `undeclared routine: 'insertShardIndex'`) blocks every push. Reads both
# repos' locks and asks the sibling checkouts about ancestry; no toolchain,
# under a second.
# Skips LOUDLY when a checkout or revision is missing;
# CT_REPROBUILD_DEPENDENCY_PINS_STRICT=1 makes that a failure.
# See the header of scripts/test-reprobuild-dependency-pins.sh.
test-reprobuild-dependency-pins:
  bash scripts/test-reprobuild-dependency-pins.sh

# Assert the `repro` this repo's PINNED `reprobuild` flake input builds can
# compile the `repro.nim` of each sibling codetracer's build enters through
# `repro exec` (today the native recorder, via src/db-backend/build.rs). The
# pin is a floor for those recipes: a sibling that adopts newer DSL breaks the
# db-backend build inside cargo (`undeclared identifier: 'pinned'` at the
# 0.2.31 pin). Resolves and builds the pinned repro through nix, never the one
# on PATH (a workspace `.envrc` swaps in `../reprobuild`). Skips LOUDLY when
# nix or the sibling is missing; CT_PINNED_REPRO_SIBLING_RECIPES_STRICT=1
# makes that a failure.
# See the header of scripts/test-pinned-repro-sibling-recipes.sh.
test-pinned-repro-sibling-recipes:
  bash scripts/test-pinned-repro-sibling-recipes.sh

# Assert every package name `repro.nim`'s `uses:` list declares (every `when`
# branch; also `buildDeps:` / `nativeBuildDeps:` / `runtimeDeps:`) resolves
# against the `reprobuild-packages` catalog this flake pins, by reprobuild's
# own rule: a catalog interface, else a bundled stdlib
# selector reprobuild has not moved out, else a repro.lock workspace producer.
# The dev shell exports that catalog as REPROBUILD_PACKAGES_ROOT, which makes
# it the ONLY catalog reprobuild consults, so a name it lacks means the recipe
# does not compile in `nix develop` (it did not, from 2026-09-30, for
# `shellcheck`). Also asserts flake.lock and repro.lock pin the catalog at the
# same revision. Locates the two pinned trees with `nix eval`; skips LOUDLY
# without nix, CT_CATALOG_COVERAGE_STRICT=1 makes that a failure.
# See the header of scripts/test-reprobuild-catalog-coverage.sh.
test-reprobuild-catalog-coverage:
  bash scripts/test-reprobuild-catalog-coverage.sh

# Run inside the dev-env to exercise its provisioned Nix, including 2.28.
test-dev-env-flake-metadata:
  bash ci/test/dev-env-flake-metadata-test.sh

# Run inside the dev-env: its Nix (2.28) locks this flake with every sibling
# checkout substituted, as a nested `repro exec` does, and no input override is
# two or more inputs deep. Skips the sibling case LOUDLY without siblings;
# CT_SIBLING_OVERRIDES_LOCK_STRICT=1 makes that a failure.
test-dev-env-sibling-overrides-lock:
  bash ci/test/dev-env-sibling-overrides-lock-test.sh

# Assert that every `flake.lock` node whose repository is checked out beside
# this one records the `lastModified` that its own `rev` actually carries. A
# node whose timestamp names one commit and whose `rev` names another is
# refused outright by nix ("mismatch in field 'lastModified'") — but only when
# nix FETCHES the input, which a warm store and a sibling-path override both
# avoid. So a hand-edited pin passes locally, passes on warm runners, and kills
# a cold one before anything has evaluated. Reads the lock and runs `git show`
# against the siblings already on disk: no network, no nix, half a second.
# Skips LOUDLY (never silently passes) when no sibling holds any locked
# revision; CT_FLAKE_LOCK_NODE_DATES_STRICT=1 makes that a failure. It does NOT
# cover the nodes with no sibling checkout — that is
# ci/test/flake-lock-metadata-test.sh, which needs the network and runs in CI.
# See the header of scripts/test-flake-lock-node-dates.sh.
test-flake-lock-node-dates:
  bash scripts/test-flake-lock-node-dates.sh

# Assert that `repro.lock` and `flake.lock` pin the same
# `codetracer-trace-format` revision, and that every committed Cargo.lock which
# reaches that sibling by path (src/db-backend, src/backend-manager, found by
# parsing the manifests) is EXACTLY the lock cargo writes for the trace-format
# tree at that pin AND for the sibling checkout on disk. A path dependency
# writes the sibling crate's own edges into the lock, so a trace-format commit
# that adds a dependency breaks `cargo build --locked` (the build's cargo actions) and
# the cargo-check pre-commit hook here unless the pins and the locks move
# together. Needs python3 and cargo, offline; a few seconds. Skips LOUDLY
# (never silently passes) when the sibling checkout or the pinned revision is
# absent; CT_SIBLING_CARGO_LOCKS_STRICT=1 makes that a failure. Its contract
# suite runs first: it needs cargo, which the lint shell (ci/lint/bash.sh, home
# of the other guards' suites) does not provide.
# See the header of scripts/test-sibling-cargo-locks.sh.
test-sibling-cargo-locks:
  bash ci/test/sibling-cargo-locks-test.sh
  bash scripts/test-sibling-cargo-locks.sh

# See the header of ci/test/ui-design-decisions.py and docs/UI-Design-Decisions.md.
test-ui-design-decisions:
  python3 ci/test/ui-design-decisions.py

# Assert the GUI harness's `npm install` leaves `src/tests/gui/yarn.lock` alone.
# npm >= 7 keeps an existing yarn.lock "up to date" by rewriting it from the
# tree it installed, and on Linux that tree has no `fsevents` (playwright's
# darwin-only optional), so every GUI run deleted the block and dirtied a
# tracked file — which `yarn install --frozen-lockfile`, the Windows/DIY
# bootstrap in env.sh, then cannot satisfy on macOS. `ci/lib/npm-install.sh`
# wraps the install and reverts the rewrite; this guard drives it with a stub
# npm so each rewrite shape (pure deletion, addition, failing install) is
# stated rather than left to whichever platform happens to run it. No network.
test-npm-install-yarn-lock:
  bash ci/test/npm-install-yarn-lock-test.sh

# Assert that every place a Python version can be observed still agrees with
# the one place it is CHOSEN (nix/python.nix): the dev shell's exports and its
# first `python3` on PATH, `.python-recorder-venv`'s interpreter, the ABI tag
# of the recorder sibling's compiled extension, and the `requires-python`
# windows the recorder declares. A CPython extension is ABI-locked to its
# minor version, so a disagreement here is not a style problem — it is
# `ct record x.py` refusing to run and the `record-python-happy-path` E2E edge
# going red. Every figure it compares is derived from an artifact or from the
# pin; nothing is restated as a literal, so bumping nix/python.nix keeps this
# green while choosing a version anywhere else does not. Reads files and runs
# interpreters; no build, seconds. Conditions it cannot observe (no venv, an
# unbuilt sibling) are printed as `n/a` and counted separately — never as
# passes. See the header of scripts/test-python-version-alignment.sh.
test-python-version-alignment:
  bash scripts/test-python-version-alignment.sh

# Assert that detect-siblings.sh can actually satisfy the prerequisite the
# RR-based backend-manager integration tests demand. Those 48 tests gate on
# CODETRACER_RR_BACKEND_PATH and tell the operator to run detect-siblings.sh
# when it is unset; that instruction was false for as long as both the script
# and the repro dev shell keyed the variable on a sibling directory named
# `codetracer-rr-backend`, which is not a repository that exists. Hermetic and
# fast (no build, no network) -- the real-checkout leg skips loudly when the
# sibling is absent, as in the non-gui lane.
test-sibling-backend-path:
  bash ci/test/sibling-backend-path-test.sh

# Assert that a sandboxed entry point (ci/lib/codetracer-home.sh, the
# user-state sandbox) reaches the host's RunQuota endpoint the way it does
# unsandboxed: `repro exec` and a lease succeed inside, through a private relay
# RunQuota verified outside, and an endpoint RunQuota refuses keeps its
# refusal. Runs a real runquotad, runquota and repro, so it needs this dev
# shell rather than the lint shell ci/test/lane-user-state-guard-test.sh runs
# in. Linux only (the sandbox is); about a minute, most of it the fixture
# project's first `repro exec`.
test-user-state-sandbox-runquota:
  bash ci/test/user-state-sandbox-runquota-test.sh

# Assert that the ct-native-replay `build-siblings` reports as built actually
# starts (`--help` with an empty environment). It once linked the machine's
# unpinned registry LLDB against codetracer's pinned glibc, reported PASS, and
# died before main, failing every native-trace GUI spec in `ct record`. Runs
# the real build of the sibling (minutes cold; cargo reuses a warm cache);
# fails, rather than skips, without the sibling.
test-build-siblings-native-backend:
  bash ci/test/build-siblings-native-backend-runs-test.sh

# Assert that `build-siblings` builds `nargo` from a noir checkout that has
# never been prepared (no `.codetracer-deps/`), as a fresh or CI clone is. Its
# entry once ran a bare `cargo build` without noir's own `just
# trace-format-nim`, so the trace writer's build script panicked with "Nim FFI
# entry point not found" and every GUI spec needing the sibling `nargo` ran
# without it. Runs the real build and noir's own fetch of the pinned Nim
# sources (network; minutes cold); fails, rather than skips, without the
# sibling.
test-build-siblings-noir:
  bash ci/test/build-siblings-noir-fresh-checkout-test.sh

# Assert that `build-siblings` names its toolchain lookup and gives up on it
# after a bound when that lookup stalls, instead of printing nothing until its
# caller's job limit cancels it (launcher-recorder-e2e's Build ct-print step).
# Replaces only `repro` with a stub that stalls; the script is the real one.
# Needs the sibling at ../codetracer-trace-format-nim; takes about 10 seconds.
test-build-siblings-toolchain-stage:
  bash ci/test/build-siblings-toolchain-stage-bounded-test.sh

# Assert that one sibling that fails to build fails `build-siblings` by
# default, and under `--keep-going` / BUILD_SIBLINGS_KEEP_GOING=1 is named
# (summary row, log tail, closing line) without failing the run, its earlier
# artifact removed. Callers that run part of `test-gui` rely on the second
# form; the whole suite relies on the first. Two scratch siblings with real
# justfiles, `repro` replaced by a pass-through; a few seconds, no network.
test-build-siblings-keep-going:
  bash ci/test/build-siblings-keep-going-test.sh

# Assert that every public repository `build-siblings` builds is pinned by
# `repro.lock` or `ci/test/siblings/repro.lock` (the two locks the
# provisioning action clones from), and that a sibling that is not checked out
# is named, with that lock, before the first build, and refuses the run under
# `--require-all` / BUILD_SIBLINGS_REQUIRE_ALL=1. Reads the real tree's
# `--list`, then a scratch workspace with its own two locks; `repro` replaced
# by a stub; a few seconds, no network.
test-build-siblings-lane-locks:
  bash ci/test/build-siblings-lane-locks-test.sh

# Assert that, at the revision `repro.lock` pins, each recorder
# `build-siblings` builds through `repro exec <recorder>` gets the tools its
# build command runs (the python recorder: `just`, `uv`, `maturin`). Checks
# the pin out into a temporary worktree beside the siblings and probes it with
# the real `repro exec`. Needs ../codetracer-python-recorder with the pinned
# commit; a minute or so per recorder once its dev shell is realised.
test-build-siblings-recorder-tools:
  bash ci/test/build-siblings-recorder-tools-test.sh

# Assert that the built output tree carries the assets `ct` reads on startup
# (`<prefix>/config/default_config.yaml` and `default_layout.json`). A build
# exits 0 when a runtime asset is simply never published -- there is no
# action to fail -- which is how `config/` stayed empty across every clean
# build of the retired tup build while `ct` died on first run with an uncaught
# OSError. `scripts/build-once.sh` runs this at the end of the build; the
# recipe exists so it can be run against an existing tree on its own.
# Defaults to the debug output tree; pass another output root to override.
require-runtime-assets OUT_ROOT="src/build-debug-repro":
  bash scripts/require-runtime-assets.sh {{OUT_ROOT}}

# The contract suite for that guard -- synthetic trees, no toolchain, ~1s.
# Also runs in the `lint-bash` job (ci/lint/bash.sh).
test-runtime-assets-guard:
  bash ci/test/require-runtime-assets-test.sh

# Build all sibling-recorder binaries that the GUI tests reach for.
# Idempotent — already-built artefacts short-circuit, so this is cheap on
# warm checkouts.  Pass `--force` to rebuild everything; `--check` to just
# report status without building.  See scripts/build-siblings.sh.
# Any sibling that fails to build fails this recipe, and with it `test-gui`.
# A caller running only some specs, whose specs fail by name on an absent
# sibling, sets BUILD_SIBLINGS_KEEP_GOING=1 (or passes `--keep-going`): the
# failures are still named, but a recorder those specs never use cannot fail
# them.
build-siblings *args:
  bash scripts/build-siblings.sh {{args}}

# Assemble the `codetracer-desktop` component bundle the `ct` launcher fronts:
#   <out-root>/codetracer-desktop@<ver>/{capabilities, bin/codetracer}
# `capabilities` is copied byte-for-byte from
# `resources/codetracer-desktop-capabilities`, and both the directory name and
# the binary filename are derived from that file's `name` / `bin` lines so they
# can never drift apart.  Requires an already-built core (`just build-once`);
# a missing core is a loud failure, not a no-op.  Output defaults to the
# gitignored `build-desktop-component/`, which is exactly the path to hand the
# launcher as CODETRACER_COMPONENTS_ROOT.  Pass `--out-root DIR`, `--copy`
# (real file instead of a symlink to the build tree) or `--help`.
# See scripts/build-desktop-component.sh and
# codetracer-specs/Testing/Launcher-Recorder-Compatibility-Tests.md §5.1.
build-desktop-component *args:
  bash scripts/build-desktop-component.sh {{args}}

# Assemble the `codetracer-tui` component bundle the same launcher fronts:
#   <out-root>/codetracer-tui@<ver>/{capabilities, bin/codetracer-tui}
# The TUI half of the recipe above, and deliberately its twin: `capabilities`
# is copied byte-for-byte from `packaging/codetracer-tui.caps`, and both the
# directory name and the binary filename come from that file's `name` / `bin`
# lines.  Requires an already-built front-end (`just build-tui`); a missing one
# is a loud failure.  Output defaults to the gitignored
# `build-tui-component/`.  Point the launcher at the SAME out-root as the
# desktop bundle to get a components tree that serves both — that is the
# arrangement `src/tests/launcher/test_launcher_routes_tui.nim` routes over.
# See scripts/build-tui-component.sh and
# codetracer-specs/Front-Ends/CodeTracer-TUI.milestones.org CTUI-12.
build-tui-component *args:
  bash scripts/build-tui-component.sh {{args}}

# Smoke-test the built AppImage on multiple Linux distros via Docker.
# Catches glibc/libgcc/libstdc++ symbol-version regressions and missing
# runtime libs that the on-NixOS build can't surface.  Pass the AppImage
# path as the first arg; defaults to ./CodeTracer.AppImage at the repo
# root (which is where `appimage-scripts/build_appimage.sh` writes it).
# See scripts/test-appimage-cross-distro.sh for distro list + tuning.
test-appimage-cross-distro APPIMAGE="./CodeTracer.AppImage" *args:
  bash scripts/test-appimage-cross-distro.sh {{args}} {{APPIMAGE}}

build-docs:
  #!/usr/bin/env bash
  cd docs/book/
  mdbook build

capture-docs-visual-screenshots:
  bash scripts/docs/capture-visual-recording-screenshots.sh

# Regenerate the isonim book's checked-in screenshots.
#
# `docs/book-isonim/static/img/visual_recordings/*.png` were placeholders with
# a PLACEHOLDERS.txt admitting the capture step was never wired: the capture
# script existed but only ever wrote into the OLD mdBook's generated/ tree,
# which is not checked in and which the new book does not read. The images the
# published book actually serves were therefore the only ones nothing could
# reproduce.
#
# The script already takes its destination from the environment, so wiring is
# a matter of pointing it at the new book rather than new capture code.
#
# It needs a built `ct_gfx_player` (codetracer-visual-replay) and a built
# `ct_cli` (codetracer-native-recorder), and it FAILS with a named remedy and
# a non-zero status when either is missing -- it does not quietly leave the
# stale images in place.
capture-book-assets:
  #!/usr/bin/env bash
  set -euo pipefail
  CODETRACER_BOOK_SCREENSHOT_DIR="$(pwd)/docs/book-isonim/static/img/visual_recordings" \
    bash scripts/docs/capture-visual-recording-screenshots.sh

# Regenerate the LiveDiff screenshots the book serves from
# `/assets/img/live_diff/`. Same discipline as `capture-book-assets`: it
# records a real Noir program, collects a real review dataset and photographs
# the real `ct review` window, and fails with a named remedy rather than
# leaving stale images in place. Needs nargo, Xvfb, xdotool and ImageMagick.
capture-deep-review-assets:
  #!/usr/bin/env bash
  set -euo pipefail
  CODETRACER_BOOK_SCREENSHOT_DIR="$(pwd)/docs/book-isonim/static/img/live_diff" \
    bash scripts/docs/capture-deep-review-screenshots.sh

# Capture the DeepReview design-review matrix (UD-0): every named view, at
# every named viewport size, in both themes.
#
# NOT the same thing as `capture-deep-review-assets` above, which produces two
# frozen images for the book from a fixture the book's prose quotes line for
# line. This produces a re-capturable matrix over a much richer corpus, for the
# visual-design-iteration loop. They share their machinery -- preflight, the
# stale-build refusal, recording, dataset collection, Xvfb -- in
# `scripts/docs/deep-review-capture-lib.sh`, and nothing else.
#
# Targeted re-capture is the common case and needs no recipe:
#   bash tools/visual-review/capture-deepreview-views.sh --view diff-flow-values --size wide --theme dark
capture-deepreview-design-views:
  bash tools/visual-review/capture-deepreview-views.sh

# The contract suite for that harness: the matrix covers what the campaign
# changes, the brief has an expected-elements block per view, and targeting
# neither re-records nor deletes the other views' captures. Never launches
# Electron; `ci/lint/bash.sh` runs it too.
test-deepreview-design-harness:
  bash tools/visual-review/deepreview-harness-test.sh

capture-docs-visual-page:
  #!/usr/bin/env bash
  set -euo pipefail
  just capture-docs-visual-screenshots
  just build-docs
  cd src/tests/gui
  node ../../../scripts/docs/capture-book-page-screenshot.mjs

# NO `--hotCodeReloading:on`, AND THAT IS NOT AN OMISSION.
#
# `repro.nim` dropped the flag from the product's `ui.js` at 092588b8 and says
# why at length; this is the SECOND place that set it, and it set it while
# compiling the same `src/frontend/ui_js.nim`. Under the flag `jsgen.mangleName`
# names a routine with `idOrSig` — a hash of the routine's own signature plus a
# MODULE-LOCAL collision counter — instead of `mangleProcNameExt`, so two
# modules can and do emit top-level functions with identical names. A JS bundle
# is one script scope: the LAST declaration wins and every caller of the first
# silently runs the second one's body. That is what stopped the renderer's
# editor from ever mounting.
#
# MEASURED ON THIS RECIPE'S OWN OUTPUT, not inherited from that commit:
#
#   --hotCodeReloading:on   17312 top-level functions, 112 DUPLICATED names
#   without it               8656 top-level functions, 0 duplicated names
#
# It bought nothing for either: no Nim file in this tree, in isonim or in
# nim-everywhere reads `defined(hotCodeReloading)`. CodeTracer's hot reload is
# the LiveReload transport gated on `-d:ctHmr` (see `build-ui-js-hmr` below),
# which is untouched by this. `ci/test/js-bundle-name-uniqueness.sh` is the
# standing guard on the class; `ci/test/renderer-extension-build.sh` asserts
# this particular bundle is duplicate-free and that the flag has not come back.
build-ui-js output:
  nim \
    -d:chronicles_enabled=off \
    -d:ctRenderer \
    --debugInfo:on \
    --lineDir:on \
    --out:{{output}} \
    js src/frontend/ui_js.nim

# The VS Code extension's two bundles (Shared-DOM-Front-Ends D5): the webview
# panel (`vscode_panel.js`: one panel over a mirror of the host's session; no
# `ui_js`, `Data`, Monaco or jQuery) and the extension host's side
# (`vscode_host.js`: the primary sessions, CommonJS, run by Node). The
# extension builds both from this checkout (its `CODETRACER_DIR`).
# `ci/test/renderer-extension-build.sh` builds them through these recipes.
build-vscode-panel output:
  nim \
    -d:chronicles_enabled=off \
    --out:{{output}} \
    js src/frontend/entries/vscode_panel.nim

build-vscode-host output:
  nim \
    -d:nodejs \
    -d:chronicles_enabled=off \
    --out:{{output}} \
    js src/frontend/entries/vscode_host.nim

# The extension host's middleware (`ct_vscode.js`): the commands that ask the
# replay directly. It runs in Node, so it must not reach the renderer's UI
# graph, which registers browser hooks on `window` as it loads;
# `ci/test/renderer-extension-build.sh` loads it under node to hold that.
build-vscode-middleware output:
  nim \
    -d:ctRenderer \
    -d:ctInExtension \
    -d:ctInCentralExtensionContext \
    --out:{{output}} \
    js src/frontend/middleware.nim

# HMR-enabled renderer build. Adds `-d:ctHmr` (which transitively
# activates `-d:isonimHmr`) so {.uiComponent.} pragmas register slots
# and `mountUiHot` boundaries listen for swaps. The runtime gate is
# the env var CT_HMR=1 — without it the transport stays uninstalled
# even in this binary, so this output can be the everyday dev binary.
# CT_HMR_BUNDLE optionally overrides the bundle file the FS watcher
# observes; the default is `src/build-debug-repro/public/ui.js`.
#
# `--hotCodeReloading:on` is absent here for the reason spelled out over
# `build-ui-js` above, and the two flags are unrelated despite both being about
# reloading: Nim's `--hotCodeReloading` is a CODEGEN mode nothing in this tree,
# isonim or nim-everywhere reads, and its only observable effect here was 112
# duplicated top-level function names. `-d:ctHmr` / `-d:isonimHmr` are what
# make this the HMR build, and they are still here.
build-ui-js-hmr output:
  nim \
    -d:chronicles_enabled=off \
    -d:ctRenderer \
    -d:ctHmr \
    -d:isonimHmr \
    --debugInfo:on \
    --lineDir:on \
    --out:{{output}} \
    js src/frontend/ui_js.nim

# Build the HMR integration fixture: a tiny standalone page that
# mounts two parametric panels via the same {.uiComponent.} +
# mountUiHot pattern production panels use. Used by the
# test-hmr-fixture target.
build-hmr-fixture:
  nim \
    -d:chronicles_enabled=off \
    -d:ctHmr \
    -d:isonimHmr \
    --path:src \
    --hints:off \
    --out:src/tests/hmr_fixture/main.js \
    js src/tests/hmr_fixture/main.nim

# Run the HMR fixture's Playwright spec. Verifies that the codetracer
# integration pattern (parametric pragma + mountUiHot wrapper)
# preserves Panel A's identity / focus / signal state across a swap of
# Panel B's slot, and contains failed swaps without touching Panel A.
# Uses the Playwright install in src/tests/gui/node_modules — the
# fixture has no node_modules of its own.
test-hmr-fixture: build-hmr-fixture
  cd src/tests/gui && ./node_modules/.bin/playwright test --config ../hmr_fixture/playwright.config.ts

test-reprobuild-macos-smoke:
  ./ci/reprobuild/macos-smoke.sh

test-reprobuild-macos-daemon-build:
  bash ci/reprobuild/macos-daemon-build.sh

test-reprobuild-linux-smoke:
  ./ci/reprobuild/linux-smoke.sh

# Drives the gosti Hyper-V backend through a fresh
# install -> verify -> uninstall cycle against the produced
# CodeTracer-Setup.exe. Requires a Windows host with Hyper-V enabled
# and a `repro-m69-hyperv` VM carrying a `base-clean` snapshot;
# gosti's HyperVBackend skips with a clear message when those
# preconditions are not met. The recipe (re)builds the installer
# first via reprobuild's `windows-installer` target, then exports
# the path through GOSTI_INSTALLER_HOST_PATH so the test picks it up.
test-windows-installer:
  #!/usr/bin/env bash
  set -euo pipefail
  case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*) ;;
    *) echo "Error: test-windows-installer requires a Windows host." >&2; exit 2 ;;
  esac

  gosti_root="${GOSTI_ROOT:-../gosti}"
  if [ ! -d "$gosti_root/src/gosti" ]; then
    echo "Error: gosti sibling not found at $gosti_root." >&2
    echo "Set GOSTI_ROOT or clone metacraft-labs/gosti alongside codetracer." >&2
    exit 2
  fi
  gosti_root="$(cd "$gosti_root" && pwd)"

  bash scripts/build-once.sh
  : "${REPROBUILD_BIN:=../reprobuild/build/bin/repro.exe}"
  "${REPROBUILD_BIN}" build windows-installer \
    --tool-provisioning="${CODETRACER_REPROBUILD_TOOL_PROVISIONING:-scoop}" \
    --log="${CODETRACER_REPROBUILD_LOG:-quiet}"

  installer="$(pwd)/non-nix-build/CodeTracer-Setup.exe"
  if [ ! -f "$installer" ]; then
    echo "Error: $installer was not produced." >&2
    exit 1
  fi

  cd "$gosti_root"
  GOSTI_INSTALLER_HOST_PATH="$installer" \
    nim r --hints:off --warnings:off --verbosity:0 \
      tests/e2e/t_gosti_hyperv_windows_installer_smoke.nim

test-reprobuild-hcr-mcr-dap:
  #!/usr/bin/env bash
  set -euo pipefail

  # Platform precondition is loudly UNSUPPORTED (exit 2) outside macOS arm64:
  # a non-macOS (or non-arm64) CI run must fail loudly naming the supported host.
  if [ "$(uname -s)" != "Darwin" ] || [ "$(uname -m)" != "arm64" ]; then
    echo "UNSUPPORTED: test-reprobuild-hcr-mcr-dap requires macOS arm64 (got $(uname -s) $(uname -m)); covered by macOS arm64 CI on aarch64-darwin." >&2
    exit 2
  fi

  # The sibling builds run HERE, after the platform check, not as just
  # dependencies of this recipe. just runs a recipe's dependencies before its
  # body, so as dependencies they ran on every host -- including the Linux
  # CI job that only asserts the UNSUPPORTED exit above -- and a failing
  # sibling build there replaced the loud exit 2 with an unrelated error.
  just ensure-ct-mcr
  just ensure-ct-native-replay

  if ! command -v repro >/dev/null 2>&1; then
    echo "SKIP: repro not on PATH (run inside the CodeTracer Nix dev shell)." >&2
    exit 0
  fi

  repo_root="$(git rev-parse --show-toplevel)"
  lock_backup=""

  resolve_sibling_repo() {
    local repo_name="$1"
    local override_var="$2"
    local sibling_var="$3"
    local override_value="${!override_var:-}"
    local sibling_value="${!sibling_var:-}"

    if [ -n "$override_value" ]; then
      printf '%s\n' "$override_value"
      return 0
    fi
    if [ -n "$sibling_value" ]; then
      printf '%s\n' "$sibling_value"
      return 0
    fi
    if [ -d "$repo_root/../$repo_name" ]; then
      (cd "$repo_root/../$repo_name" && pwd)
      return 0
    fi
    if [ -d "$repo_root/../../$repo_name" ]; then
      (cd "$repo_root/../../$repo_name" && pwd)
      return 0
    fi

    printf '%s\n' "$repo_root/../$repo_name"
  }

  # --- Reprobuild source tree ---
  # Detection order: explicit override -> non-store REPROBUILD_SOURCE_ROOT ->
  # ../reprobuild sibling. Honest-SKIP (not exit 1) when none carries the
  # repro_hcr_agent library — e.g. the sibling is not checked out.
  reprobuild_sibling_root="$(resolve_sibling_repo reprobuild CODETRACER_REPROBUILD_REPO_PATH CT_REPROBUILD_SIBLING)"
  reprobuild_root="${CODETRACER_REPROBUILD_REPO_PATH:-}"
  if [ -z "$reprobuild_root" ] && [ -n "${REPROBUILD_SOURCE_ROOT:-}" ] && [[ "$REPROBUILD_SOURCE_ROOT" != /nix/store/* ]]; then
    reprobuild_root="$REPROBUILD_SOURCE_ROOT"
  fi
  if [ -z "$reprobuild_root" ] && [ -d "$reprobuild_sibling_root/libs/repro_hcr_agent" ]; then
    reprobuild_root="$reprobuild_sibling_root"
  fi
  if [ -z "$reprobuild_root" ]; then
    reprobuild_root="${REPROBUILD_SOURCE_ROOT:-$reprobuild_sibling_root}"
  fi
  if [ ! -d "$reprobuild_root/libs/repro_hcr_agent" ]; then
    echo "SKIP: reprobuild sibling not detected (set CT_REPROBUILD_SIBLING / CODETRACER_REPROBUILD_REPO_PATH or check it out at \$METACRAFT_ROOT/reprobuild; looked at $reprobuild_root)." >&2
    exit 0
  fi
  export REPROBUILD_SOURCE_ROOT="$reprobuild_root"
  export CODETRACER_REPROBUILD_REPO_PATH="${CODETRACER_REPROBUILD_REPO_PATH:-$reprobuild_root}"

  repro_bin="$(command -v repro || true)"
  if [ -z "${REPRO_MONITOR_SHIM_LIB:-}" ]; then
    if [ -n "$repro_bin" ] && [ -f "$(dirname "$repro_bin")/../lib/librepro_monitor_shim.dylib" ]; then
      export REPRO_MONITOR_SHIM_LIB="$(cd "$(dirname "$repro_bin")/../lib" && pwd)/librepro_monitor_shim.dylib"
    elif [ -f "$reprobuild_root/build/lib/librepro_monitor_shim.dylib" ]; then
      export REPRO_MONITOR_SHIM_LIB="$reprobuild_root/build/lib/librepro_monitor_shim.dylib"
    fi
  fi


  # --- ct-native-replay (codetracer-native-backend sibling) ---
  # Built on demand by the ensure-ct-native-replay prerequisite. Honest-SKIP
  # when the sibling is absent.
  native_backend="$(resolve_sibling_repo codetracer-native-backend CODETRACER_NATIVE_BACKEND_REPO_PATH CT_CODETRACER_NATIVE_BACKEND_SIBLING)"
  if [ ! -d "$native_backend" ]; then
    echo "SKIP: codetracer-native-backend sibling not detected (set CT_CODETRACER_NATIVE_BACKEND_SIBLING / CODETRACER_NATIVE_BACKEND_REPO_PATH or check it out at \$METACRAFT_ROOT/codetracer-native-backend)." >&2
    exit 0
  fi
  native_replay="$native_backend/target/debug/ct-native-replay"
  if [ ! -x "$native_replay" ]; then
    echo "SKIP: ct-native-replay not built at $native_replay (ensure-ct-native-replay could not produce it)." >&2
    exit 0
  fi
  if [ -z "${LLDB_LIB_PATH:-}" ]; then
    lldb_out="$(nix build --no-link --print-out-paths nixpkgs#lldb)"
    export LLDB_LIB_PATH="$lldb_out/lib"
  fi

  # --- ct-mcr (codetracer-native-recorder sibling) ---
  # Built on demand by the ensure-ct-mcr prerequisite. Honest-SKIP when the
  # sibling or its built binary is absent.
  native_recorder="$(resolve_sibling_repo codetracer-native-recorder CODETRACER_NATIVE_RECORDER_REPO_PATH CT_CODETRACER_NATIVE_RECORDER_SIBLING)"
  if [ ! -d "$native_recorder" ]; then
    echo "SKIP: codetracer-native-recorder sibling not detected (set CT_CODETRACER_NATIVE_RECORDER_SIBLING / CODETRACER_NATIVE_RECORDER_REPO_PATH or check it out at \$METACRAFT_ROOT/codetracer-native-recorder)." >&2
    exit 0
  fi
  ct_mcr=""
  for cand in "$native_recorder/ct_cli/ct_cli-debug" "$native_recorder/ct_cli/ct_cli"; do
    if [ -x "$cand" ]; then ct_mcr="$cand"; break; fi
  done
  if [ -z "$ct_mcr" ]; then
    echo "SKIP: ct-mcr not built under $native_recorder/ct_cli (ensure-ct-mcr could not produce it)." >&2
    exit 0
  fi

  mcr_path_dir="$(mktemp -d "${TMPDIR:-/tmp}/codetracer-m3-ct-mcr.XXXXXX")"
  cleanup() {
    rm -rf "$mcr_path_dir"
    if [ -n "$lock_backup" ] && [ -f "$lock_backup" ]; then
      cp "$lock_backup" "$repo_root/src/db-backend/Cargo.lock"
      rm -f "$lock_backup"
    fi
  }
  trap cleanup EXIT
  ln -sf "$ct_mcr" "$mcr_path_dir/ct-mcr"

  export CT_NATIVE_REPLAY_PATH="$native_replay"
  export CT_NATIVE_REPLAY_BIN="$native_replay"
  export CODETRACER_CT_NATIVE_REPLAY_CMD="$native_replay"
  export CODETRACER_CT_MCR_CMD="$ct_mcr"
  export PATH="$mcr_path_dir:$native_backend/target/debug:$PATH"
  export DYLD_LIBRARY_PATH="$LLDB_LIB_PATH${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}"

  cd src/db-backend
  lock_backup="$(mktemp "${TMPDIR:-/tmp}/codetracer-m3-cargo-lock.XXXXXX")"
  cp Cargo.lock "$lock_backup"
  # The test builds offline; download first what this machine lacks.
  cargo fetch --quiet --offline 2>/dev/null || cargo fetch
  cargo test --offline --no-default-features --features io-transport,syntax-highlight \
    --test reprobuild_hcr_mcr_dap_test -- --nocapture

test-reprobuild-hcr-in-codetracer:
  #!/usr/bin/env bash
  set -euo pipefail

  # Platform precondition is loudly UNSUPPORTED (exit 2) outside macOS arm64.
  if [ "$(uname -s)" != "Darwin" ] || [ "$(uname -m)" != "arm64" ]; then
    echo "UNSUPPORTED: test-reprobuild-hcr-in-codetracer requires macOS arm64 direct HCR (got $(uname -s) $(uname -m)); covered by macOS arm64 CI on aarch64-darwin." >&2
    exit 2
  fi

  # The sibling builds run HERE, after the platform check, not as just
  # dependencies of this recipe. just runs a recipe's dependencies before its
  # body, so as dependencies they ran on every host -- including the Linux
  # CI job that only asserts the UNSUPPORTED exit above -- and a failing
  # sibling build there replaced the loud exit 2 with an unrelated error.
  just ensure-ct-mcr
  just ensure-ct-native-replay

  if ! command -v repro >/dev/null 2>&1; then
    echo "SKIP: repro not on PATH (run inside the CodeTracer Nix dev shell)." >&2
    exit 0
  fi

  repo_root="$(git rev-parse --show-toplevel)"

  resolve_sibling_repo() {
    local repo_name="$1"
    local override_var="$2"
    local sibling_var="$3"
    local override_value="${!override_var:-}"
    local sibling_value="${!sibling_var:-}"

    if [ -n "$override_value" ]; then
      printf '%s\n' "$override_value"
      return 0
    fi
    if [ -n "$sibling_value" ]; then
      printf '%s\n' "$sibling_value"
      return 0
    fi
    if [ -d "$repo_root/../$repo_name" ]; then
      (cd "$repo_root/../$repo_name" && pwd)
      return 0
    fi
    if [ -d "$repo_root/../../$repo_name" ]; then
      (cd "$repo_root/../../$repo_name" && pwd)
      return 0
    fi

    printf '%s\n' "$repo_root/../$repo_name"
  }

  # --- Reprobuild source tree --- honest-SKIP when absent (not exit 1).
  reprobuild_root="${CODETRACER_REPROBUILD_REPO_PATH:-}"
  if [ -z "$reprobuild_root" ] && [ -n "${REPROBUILD_SOURCE_ROOT:-}" ] && [[ "$REPROBUILD_SOURCE_ROOT" != /nix/store/* ]]; then
    reprobuild_root="$REPROBUILD_SOURCE_ROOT"
  fi
  if [ -z "$reprobuild_root" ]; then
    reprobuild_root="$(resolve_sibling_repo reprobuild CODETRACER_REPROBUILD_REPO_PATH CT_REPROBUILD_SIBLING)"
  fi
  if [ ! -d "$reprobuild_root/libs/repro_hcr_agent" ]; then
    echo "SKIP: reprobuild sibling not detected (set CT_REPROBUILD_SIBLING / CODETRACER_REPROBUILD_REPO_PATH or check it out at \$METACRAFT_ROOT/reprobuild; looked at $reprobuild_root)." >&2
    exit 0
  fi
  export REPROBUILD_SOURCE_ROOT="$reprobuild_root"
  export CODETRACER_REPROBUILD_REPO_PATH="${CODETRACER_REPROBUILD_REPO_PATH:-$reprobuild_root}"

  # --- ct-native-replay (built on demand by ensure-ct-native-replay) ---
  native_backend="$(resolve_sibling_repo codetracer-native-backend CODETRACER_NATIVE_BACKEND_REPO_PATH CT_CODETRACER_NATIVE_BACKEND_SIBLING)"
  if [ ! -d "$native_backend" ]; then
    echo "SKIP: codetracer-native-backend sibling not detected (set CT_CODETRACER_NATIVE_BACKEND_SIBLING / CODETRACER_NATIVE_BACKEND_REPO_PATH or check it out at \$METACRAFT_ROOT/codetracer-native-backend)." >&2
    exit 0
  fi
  if [ "$(uname -s)" = "Darwin" ] && [ -z "${CT_NATIVE_REPLAY_PATH:-}" ] && [ -z "${CT_NATIVE_REPLAY_BIN:-}" ] && [ -z "${CODETRACER_CT_NATIVE_REPLAY_CMD:-}" ] && [ -x "$native_backend/target/debug/ct-native-replay" ]; then
    (cd "$native_backend" && "$repo_root/ci/lib/build-quietly.sh" "ct-native-replay's signature" just sign-macos-binary)
  fi
  if [ -z "${CT_NATIVE_REPLAY_PATH:-}" ] && [ -z "${CT_NATIVE_REPLAY_BIN:-}" ] && [ -z "${CODETRACER_CT_NATIVE_REPLAY_CMD:-}" ] && [ -x "$native_backend/target/debug/ct-native-replay" ]; then
    export CT_NATIVE_REPLAY_PATH="$native_backend/target/debug/ct-native-replay"
    export CT_NATIVE_REPLAY_BIN="$CT_NATIVE_REPLAY_PATH"
    export CODETRACER_CT_NATIVE_REPLAY_CMD="$CT_NATIVE_REPLAY_PATH"
  fi

  # --- ct-mcr (built on demand by ensure-ct-mcr) ---
  native_recorder="$(resolve_sibling_repo codetracer-native-recorder CODETRACER_NATIVE_RECORDER_REPO_PATH CT_CODETRACER_NATIVE_RECORDER_SIBLING)"
  if [ ! -d "$native_recorder" ]; then
    echo "SKIP: codetracer-native-recorder sibling not detected (set CT_CODETRACER_NATIVE_RECORDER_SIBLING / CODETRACER_NATIVE_RECORDER_REPO_PATH or check it out at \$METACRAFT_ROOT/codetracer-native-recorder)." >&2
    exit 0
  fi
  if [ -z "${CODETRACER_CT_MCR_CMD:-}" ] && [ "$(uname -s)" = "Darwin" ] && [ -x "$native_recorder/ct_cli/ct_cli-debug" ]; then
    export CODETRACER_CT_MCR_CMD="$native_recorder/ct_cli/ct_cli-debug"
  fi
  if [ -z "${CODETRACER_CT_MCR_CMD:-}" ] && [ -x "$native_recorder/ct_cli/ct_cli" ]; then
    export CODETRACER_CT_MCR_CMD="$native_recorder/ct_cli/ct_cli"
  fi
  if [ -z "${LLDB_LIB_PATH:-}" ]; then
    for candidate in /nix/store/*lldb*/lib; do
      if [ -e "$candidate/liblldb.dylib" ]; then
        export LLDB_LIB_PATH="$candidate"
        break
      fi
    done
  fi
  if [ -n "${LLDB_LIB_PATH:-}" ]; then
    export DYLD_LIBRARY_PATH="$LLDB_LIB_PATH${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}"
  fi

  # Build the ct binary on demand only once all preconditions are satisfied,
  # so a platform/sibling SKIP above exits cleanly without an expensive build.
  just build-once

  ct_bin="${CODETRACER_BUILD_DIR:-$repo_root/src/build-debug-repro}/bin/ct"
  if [ ! -x "$ct_bin" ]; then
    echo "Error: CodeTracer build did not produce executable ct at $ct_bin" >&2
    exit 1
  fi
  export PATH="$repo_root/src/build-debug-repro/bin:$PATH"

  cd src/db-backend
  # The test builds offline; download first what this machine lacks.
  cargo fetch --quiet --offline 2>/dev/null || cargo fetch
  cargo test --offline --no-default-features --features io-transport,syntax-highlight \
    --test reprobuild_hcr_in_codetracer_test -- --nocapture

# End-to-end HMR test against the actual ct binary. Requires
# `just build` (or `just build-once`) to have produced the
# HMR-enabled renderer at src/build-debug-repro/bin/ct. Tests:
#   - JS-bundle hot reload by directly mutating ui.js
#   - CSS LiveReload by directly mutating loader.css
#   - No full-page navigation across a JS reload
#
# Uses an Xvfb display under Linux/macOS, the native display under
# Windows — same scheme the broader test-gui recipe uses.
test-hmr-e2e:
  #!/usr/bin/env bash
  set -e
  export CODETRACER_ELECTRON_ARGS="${CODETRACER_ELECTRON_ARGS:---no-sandbox --no-zygote --disable-gpu --disable-gpu-compositing --disable-dev-shm-usage}"

  case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*|*_NT*)
      cd src/tests/gui && ./node_modules/.bin/playwright test tests/hmr/hmr_views_and_styles.spec.ts
      ;;
    *)
      # Started through the shared helper, which waits for the display to
      # answer instead of sleeping (scripts/lib/own-xvfb.sh).
      . "{{justfile_directory()}}/scripts/lib/own-xvfb.sh"
      trap "own_xvfb_stop" EXIT
      own_xvfb_start -screen 0 1920x1080x24 -nolisten tcp || exit 1
      cd src/tests/gui && ./node_modules/.bin/playwright test tests/hmr/hmr_views_and_styles.spec.ts
      ;;
  esac

# Refresh the Agent Harbor fixtures the front-end prototypes are built over.
# The captured set is private and is written beside this checkout, never into
# a public repository: a READ-ONLY snapshot of the Agent Harbor server `ah` is
# configured with, campaign plans, branch diffs, `ct test` runs with a trace,
# and agents driven by scenario files on Agent Harbor's mock server and mock
# agent. The synthetic set public builds use
# (../nim-agents-isonim-viewmodels/fixtures/agent-harbor) is regenerated too.
# Then the scrub check (no credential, prompt or infrastructure identifier in a
# fixture; no private fixture in a public repository) and its self-test, which
# plants a credential, a prompt and private fixtures and must see the check
# fail on each. See scripts/capture-agent-harbor-fixtures.sh for the
# prerequisites.
[positional-arguments]
capture-agent-harbor-fixtures *args:
  bash scripts/capture-agent-harbor-fixtures.sh capture "$@"

# The scrub check and its self-test alone, over the fixture sets as they are.
[positional-arguments]
check-agent-harbor-fixtures *args:
  bash scripts/capture-agent-harbor-fixtures.sh check "$@"

# Write StoryBook's story files from the one story declaration,
# `src/frontend/stories/codetracer_stories.nim`, into the git-ignored
# `storybook/stories/generated/` (one CSF file per section, plus
# `stories.json`, the StoryBook id of every story). The IsoNim Editor instance
# (`just isonim-editor-codetracer`) reads the same declaration, so the two
# review surfaces cannot show different stories.
storybook-stories:
  nim r --hints:off tools/stories/emit_storybook_stories.nim

# The IsoNim Editor instance over CodeTracer's stories (the same declaration
# StoryBook's are generated from), with design review and agent sessions in
# this checkout. Serves on 127.0.0.1:6106 until stopped (`--port N`, `--bind
# ADDR`, a loopback address); from another computer, forward the port with
# `ssh -L 6106:127.0.0.1:6106 <host>`. `--smoke` builds it, serves it on a free loopback port with a
# deterministic test agent, checks it in a headless browser and exits 0/1.
# See scripts/isonim-editor-codetracer.sh.
[positional-arguments]
isonim-editor-codetracer *args:
  bash scripts/isonim-editor-codetracer.sh "$@"

# e2e_codetracer_instance_layouts_fit_and_100: builds the IsoNim Editor
# instance into its own tree, serves it on a free loopback port and checks, in
# headless Chromium at 1920x1080 and in both themes, that every full-window
# layout story (Layouts L1 to L14) opened at the Wide screen type fits the
# preview area and shows at 100% with scrollbars, by measurement. Screenshots,
# measurements.json and results.json land in
# build/isonim-editor-codetracer-layouts/layouts/.
# See tools/isonim-editor/layouts-fit-and-100.mjs.
test-isonim-editor-layouts-fit-and-100:
  bash scripts/isonim-editor-codetracer.sh --layouts-fit-and-100

# The compile is a script, not a recipe body, so `ci/test/stale-artefact-guards-test.sh`
# can run the stamp against a stub `nim`. The stamp is what lets the bundle read as
# fresh when nim wrote the same bytes and left its mtime alone; see the header of
# scripts/build-storybook-components.sh.
build-storybook-components: storybook-stories
  bash scripts/build-storybook-components.sh

# Install `storybook/node_modules` from the committed lockfile.
#
# Every `npm run` under `storybook/` resolves its binary from that directory's
# `node_modules/.bin`, and NOTHING in this repo ever created it: the recipes
# below jumped straight to `npm run build-storybook`, which fails with
# `storybook: command not found`. Because `just test-e2e` with no arguments
# routes through `ensure-storybook-static` -> `storybook-build`, that missing
# directory made the bare entry point unrunnable, and every `*storybook*.spec.ts`
# a permanent red that no one could act on. `npm ci` from the committed
# `package-lock.json` takes ~17s and is idempotent, so the guard below is a
# no-op on a warm checkout.
#
# THE WARM-CHECKOUT GUARD ASKED THE WRONG QUESTION and the body now lives in
# `scripts/storybook-deps.sh`, which explains why and can be executed against a
# synthetic tree by `ci/test/stale-artefact-guards-test.sh`. In short: `[ -x
# node_modules/.bin/storybook ]` is existence, and what this needs is that the
# installed tree matches `package-lock.json` -- so a lockfile change was never
# installed on any machine that had run this once.
storybook-deps:
  bash scripts/storybook-deps.sh

# Compile the stylesheets StoryBook draws (`src/build-debug-repro/frontend/styles/`,
# mounted by storybook/.storybook/main.ts) through repro.nim's `frontend-styles`
# target. Without it a StoryBook built after a `.styl` edit drew the CSS of the
# last `just build-once`. See scripts/build-storybook-styles.sh.
storybook-styles:
  bash scripts/build-storybook-styles.sh

# Build the public resources StoryBook mounts (`src/build-debug-repro/public`,
# a `staticDirs` entry in storybook/.storybook/main.ts) through repro.nim's
# `frontend-public-resources` target. `storybook build` refuses a missing static
# directory (exit 7), and nothing but `just build-once` built this one. Its own
# recipe, not a step of `storybook-styles`: the two build different targets
# for different mounts, and `storybook-styles` stamps the stylesheets it
# compiles, a stamp the public tree has no part in. See
# scripts/build-storybook-public.sh.
storybook-public:
  bash scripts/build-storybook-public.sh

# Both of the above in ONE `repro build`: what `storybook` and
# `storybook-build` need. A `repro build` spends about 45 s on a warm tree
# loading the recipe and every sibling recipe it reaches, whatever the target,
# and the two targets' own cache checks take a fraction of a second, so two
# recipes paid that twice per StoryBook build. Same targets, same stamp. See
# scripts/build-storybook-recipe-outputs.sh.
storybook-recipe-outputs:
  bash scripts/build-storybook-recipe-outputs.sh styles public

# THE STYLES AND THE PUBLIC RESOURCES COME FIRST because the components compile
# reads one of their outputs. Their build runs `scripts/build-once.sh`, which
# regenerates isonim's Tailwind map (`scripts/build-tailwind.sh` -> isonim's
# `build/tailwind-styles.json`) on every run, and
# `src/frontend/storybook_components.nim` embeds that map at compile time
# through isonim's `dsl/tailwind.nim` (`staticRead`, or `{}` when the file is
# missing). Compiled first, the bundle embedded the map from before this
# build, or none at all on a tree that never had one, and the freshness check
# then refused it, rightly, for a map written after its compile. Nothing flows
# the other way: the extract scans isonim's `src` and this repo's
# `src/frontend`, which the compile does not write (it writes
# `storybook/dist`). See tools/visual-review/storybook-freshness.mjs
# (`RECIPE_OUTPUTS`) for a styles run after the compile.
storybook: storybook-recipe-outputs build-storybook-components storybook-deps
  cd storybook && npm run storybook

storybook-build: storybook-recipe-outputs build-storybook-components storybook-deps
  chmod -R u+w storybook/storybook-static 2>/dev/null || true
  rm -rf storybook/storybook-static
  cd storybook && npm run build-storybook
  # webpack/storybook exit 0 on an empty output tree; assert the
  # artefact `ensure-storybook-static` promises its callers.
  test -f storybook/storybook-static/index.html

storybook-check-styles: storybook-deps
  cd storybook && npm run check-styles

# `just storybook-build` serves the stylesheets as they are in the tree: makes
# the build tree's CSS stale, runs the recipe, and compares every served sheet
# byte for byte with what stylus compiles from src/frontend/styles now. Needs
# the dev shell. See ci/test/storybook-styles-test.sh.
test-storybook-styles:
  bash ci/test/storybook-styles-test.sh

# Render EVERY story (both themes) from a fresh `storybook-static` and fail on
# a placeholder ("No structure story registered", or an empty / loading /
# error state, or nothing but lines worded as an empty, loading or error
# message, in a story that declares data), an empty panel (nothing visible beyond chrome, the panel's own name
# and Monaco's gutter), a panel at another type size than the window's (one
# mounted outside the app's `#ROOT > .session-container`), a console error, a
# page error, a failed or aborted request (only the theme stylesheet a theme
# switch supersedes is excused) or a play check that threw; a story that
# declares a state must show it. Each story's declared state is in
# `src/frontend/stories/codetracer_stories.nim`. The self-test plants each
# failure into a story that passes and fails unless the check catches every
# one. Options after `--` go to the script
# (`--filter <id-part>`, `--theme dark`, `--jobs N`, `--shots <dir>`,
# `--url <running storybook>`); see storybook/scripts/check-story-render.mjs.
[positional-arguments]
storybook-check-render *args: storybook-build
  node storybook/scripts/check-story-render.mjs --self-test
  node storybook/scripts/check-story-render.mjs "$@"

# Count the whole-document restyles the Changes panel's path cuts cost
# (`ChangesCodeLongKeyboard` at 360px, 300 cuts) from Chromium's
# `UpdateLayoutTree` element counts, and fail when the cuts, an inline-style
# write or an inserted element restyle the whole document; also checks that
# the caption bar's welcome-screen switch still switches. Counts, not time, so
# a loaded host cannot flip the verdict. The self-test plants the old
# `:root:has([style...])` caption rule, a `:root:has()` naming a class, a
# forced caption height and an uncut 1440px mount, and fails unless each is
# caught. See storybook/scripts/check-style-invalidation.mjs; its static
# sibling is `just test-css-has-invalidation`.
storybook-check-style-invalidation *args: storybook-build
  node storybook/scripts/check-style-invalidation.mjs --self-test {{args}}

# Check directories of captures written by tools/visual-review/capture-storybook.mjs
# (which shoots only stories the render check's judge passes, and records each
# image's verdict in the directory's capture-verdicts.json): every PNG must be
# the one a judged capture wrote, and must draw something inside each box where
# its story drew content. Runs the check's self-test first. `--pixels-only`
# judges the images on their pixels alone.
[positional-arguments]
check-storybook-captures *args:
  node tools/visual-review/check-storybook-captures.mjs --self-test
  node tools/visual-review/check-storybook-captures.mjs "$@"

[positional-arguments]
ensure-storybook-static *args:
  #!/usr/bin/env bash
  set -euo pipefail

  needs_storybook=0
  if [ "$#" -eq 0 ]; then
    needs_storybook=1
  fi

  for arg in "$@"; do
    case "$arg" in
      *storybook*)
        needs_storybook=1
        ;;
    esac

    target=""
    if [ -e "$arg" ]; then
      target="$arg"
    elif [ -e "src/tests/gui/$arg" ]; then
      target="src/tests/gui/$arg"
    fi

    if [ -d "$target" ] && [ -n "$(find "$target" -name '*storybook*.spec.ts' -print -quit)" ]; then
      needs_storybook=1
    fi
  done

  if [ "$needs_storybook" -eq 1 ]; then
    # When CODETRACER_SKIP_INFRA_TESTS=1 and the static tree already exists,
    # skip the storybook rebuild.  storybook-build runs `repro build` as a
    # recipe-outputs step; that compilation can fail on a workspace whose
    # sibling repro.nim files use a newer reprobuild API than the installed
    # binary.  The static tree is sufficient for the storybook spec files that
    # remain in the testIgnore-exempt suite under CODETRACER_SKIP_INFRA_TESTS.
    if [ "${CODETRACER_SKIP_INFRA_TESTS:-0}" = "1" ] && \
       [ -f storybook/storybook-static/index.html ]; then
      : # already built; skip for infra-skipped run
    else
      just storybook-build
    fi
  fi

serve-docs hostname="localhost" port="3000":
  #!/usr/bin/env bash
  cd docs/book/
  mdbook serve --hostname {{hostname}} --port {{port}}

# Live docs.codetracer.com dev server (hot reload) — the isonim-docs book in
# docs/book-isonim. Runnable from the repo root: it enters that book's dev
# shell (the isonim-docs framework flake, which brings nim/node/just) and runs
# its dev-docs recipe. See docs/book-isonim/README.md. Default: http://127.0.0.1:8000
dev-docs port='8000' host='127.0.0.1':
  #!/usr/bin/env bash
  set -euo pipefail
  cd docs/book-isonim
  # Prefer the live sibling isonim checkout (as docs/book-isonim/.envrc does),
  # else fall back to the pinned github input in isonim-docs/flake.lock.
  overrides=()
  [[ -d ../../../isonim ]] && overrides+=(--override-input isonim path:../../../isonim)
  exec nix develop path:../../../isonim-docs "${overrides[@]}" -c just dev-docs {{port}} {{host}}

build-deb-package file_sizes_report="false":
  #!/usr/bin/env bash
  # https://nixos.org/manual/nix/stable/command-ref/new-cli/nix3-bundle.html
  # TODO: We should pin the revison of the bundlers repo by adding it to our
  #       development flake.
  nix bundle --bundler github:NixOS/bundlers#toDEB --print-build-logs ".?submodules=1#codetracer"

  # TODO Can we change this and use in the command above?
  # `nix bundle` doesn't seem to have parameters controlling this and right now
  # it selects these names by default. The appearance of the version number in
  # the filename is particularly problematic because it means that this script
  # will be broken after each upgrade.
  OUT_DIR=deb-single-codetracer-bin-codetracer/
  DEB_PACKAGE_NAME=codetracer-bin-codetracer_1.0_amd64.deb

  if [[ "{{file_sizes_report}}" == "true" ]]; then
    REPORT_FILE="codetracer-deb-file-sizes-report.txt"
    echo Generating file sizes report...
    dpkg -c $OUT_DIR/$DEB_PACKAGE_NAME > "$REPORT_FILE"
    echo $REPORT_FILE written!
    echo You can load the produced file in Excel/LibreOffice by treating it as a fixed-width CSV file.
  fi

build-nix-app-image:
  #!/usr/bin/env bash
  # https://nixos.org/manual/nix/stable/command-ref/new-cli/nix3-bundle.html
  # TODO: We should pin the revison of the bundlers repo by adding it to our
  #       development flake.
  nix bundle --bundler github:ralismark/nix-appimage --print-build-logs ".?submodules=1#codetracer"

build-macos-app:
  bash non-nix-build/build.sh

build-dmg:
  CODETRACER_REPROBUILD_TARGET=.#dmg bash scripts/build-once.sh

build-app-image:
  ./appimage-scripts/build_appimage.sh


# Run all Rust tests (db-backend unit + integration, backend-manager,
# and the shared leaf crates those two both depend on).
test-rust:
  #!/usr/bin/env bash
  set -e
  # A test that skips for a missing prerequisite is counted as PASSED, and
  # nextest does not print a passing test's output, so its banner never reaches
  # the log. The test gates append each skip to this report instead, and it is
  # printed when the recipe ends, pass or fail, one line per skipped test (and
  # as a GitHub warning annotation in CI), so every skip is reported by the
  # lane that took it.
  skip_report="$(mktemp "${TMPDIR:-/tmp}/codetracer-test-skips.XXXXXX")"
  export CODETRACER_TEST_SKIP_REPORT="$skip_report"
  report_skips() {
    if [ -s "$skip_report" ]; then
      echo
      echo "SKIPPED (NOT VERIFIED): $(sort -u "$skip_report" | wc -l | tr -d ' ') test(s) asserted nothing in this lane:"
      sort -u "$skip_report" | while IFS= read -r line; do
        echo "  $line"
        if [ -n "${GITHUB_ACTIONS:-}" ]; then
          echo "::warning title=Test skipped (not verified)::$line"
        fi
      done
    fi
    rm -f "$skip_report"
  }
  # Every test, and every replay-server / ct-native-replay / session-manager
  # it spawns, resolves its trace index, recordings, config, caches and tmp
  # dir under a scratch CODETRACER_HOME (libs/ct-home), never the
  # developer's profile. Not a `.cargo/config.toml` [env]: that would move a
  # developer's own `cargo run` too.
  source ci/lib/codetracer-home.sh
  # On Linux the recipe runs again inside a sandbox over the user's state, so
  # only its own writes can fail it (ci/lib/codetracer-home.sh).
  ct_user_state_stage_sandbox rust-tests bash "$0" || :
  ct_export_scratch_codetracer_home rust-tests
  trap '_ct_rc=$?; report_skips; ct_remove_scratch_codetracer_home rust-tests; ct_user_state_guard_exit rust-tests "$_ct_rc"' EXIT
  # Every nextest run below goes to its end (`--no-fail-fast`): one failing
  # test would otherwise leave the rest of its crate without a verdict. The
  # recipe still stops after the first run that had a failure.
  # The resolver itself (both sides of the CODETRACER_HOME contract).
  ( cd libs/ct-home && {{rqt}} cargo test )
  # `libs/ct-dap-client` is a plain path dev-dependency of src/db-backend, so
  # db-backend's run never builds its test targets. Its own tests cover the
  # DAP runners' ct-native-replay finder, which must resolve the worker the
  # db-backend harness recorded with.
  ( cd libs/ct-dap-client && {{rqt}} cargo test )
  # `libs/ct-data-breakpoints` holds the admission rules for DAP data
  # breakpoints (watchpoints) and is a plain path dependency of BOTH
  # src/db-backend and src/backend-manager -- neither of which builds a
  # dependency's test targets. Without this line its tests are dark, and
  # its `conformance_cases()` table is exactly what the mock/real parity
  # tests in those two crates are anchored to. A dark anchor is not an
  # anchor. (ci/test/rust-test-crate-coverage.sh is the gate that says so.)
  ( cd libs/ct-data-breakpoints && {{rqt}} cargo nextest run --release --no-fail-fast )
  # `libs/ct-open-beneath` is the one rule both read sides (backend-manager's
  # MCP `read_source_file`, db-backend's reads of a recording's source copies)
  # open recorded paths through, without following a symlink below the base.
  # It is a path dependency of both, so for the reason above its tests --
  # the checks on that confinement -- run only here.
  ( cd libs/ct-open-beneath && {{rqt}} cargo test )
  # `libs/ct-flow-wire` elides and restores the default fields of a flow
  # update's step values (`valueEncoding: "elided-defaults-1"`), a path
  # dependency of src/db-backend, libs/ct-dap-client and
  # src/backend-manager; its round-trip tests run only here.
  ( cd libs/ct-flow-wire && {{rqt}} cargo test )
  pushd src/db-backend
  # Unit tests (inside the binary)
  {{rqt}} cargo nextest run --release --no-fail-fast --bin replay-server
  # Run ignored unit tests separately.  When the binary happens to
  # have no #[ignore]'d tests at all, nextest exits with code 4
  # ("no tests to run") which we don't want to surface as a failure
  # of the whole ``just test`` invocation.  Tolerate that specific
  # exit code while still failing on any real test failure.
  #
  # Tests named `manual_*` are hooks a developer runs on purpose against an
  # input nothing in the suite produces (e.g. `just test-valid-trace <dir>`);
  # they are ignored so they never count as passed, and fail if run without
  # their input, so they are left out of this sweep by name.
  {{rqt}} cargo nextest run --release --no-fail-fast --bin replay-server --run-ignored ignored-only -E 'not test(/::manual_/)' || \
    if [ "$?" = "4" ]; then \
      echo "  (no ignored tests in replay-server; treating as no-op)"; \
    else \
      exit "$?"; \
    fi
  # The cross-process recordings some integration tests replay are produced at
  # test time by scripts/materialize-recording.sh, which drives the web
  # recording through `session-manager` and refuses to record without it. Build
  # it before the integration tests rather than after them.
  # The build lands wherever CARGO_TARGET_DIR points (the CI runners set it),
  # not necessarily under src/backend-manager/target where the script looks,
  # so the path cargo reports is handed to the script explicitly.
  pushd ../backend-manager
  session_manager="$({{rqj}} cargo build --release --bin session-manager --message-format=json-render-diagnostics \
    | jq -r 'select(.reason == "compiler-artifact" and .executable != null) | .executable' | tail -n 1)"
  popd
  if [ ! -x "$session_manager" ]; then
    echo "error: cargo build of session-manager reported no executable" >&2
    exit 1
  fi
  export CODETRACER_RECORD_WEB_BIN="$session_manager"
  # Integration tests (tests/*.rs): DAP protocol, flow tests, etc. A test
  # whose recorder or tool a lane does not provide is excluded through that
  # lane's not-provided list (below), which names where it runs instead.
  #
  # The rr origin tests (`rr::` in origin_rr_dap_test) fail when rr or
  # ct-native-replay is missing; they do not skip. A lane with no rr backend
  # declares CODETRACER_RR_BACKEND_PRESENT=0 (ci/test/non-gui.sh does), and
  # then they are excluded here, by name, and the exclusion is printed, rather
  # than run and counted as passed. They run in cross-repo-tests.yml's
  # rr-backend-tests job.
  filter='all()'
  if [ "${CODETRACER_RR_BACKEND_PRESENT:-}" = "0" ]; then
    filter="$filter and not (binary(origin_rr_dap_test) and test(/^rr::/))"
    echo "NOT RUN in this lane (CODETRACER_RR_BACKEND_PRESENT=0): the rr origin tests"
    echo "  origin_rr_dap_test rr::*   -- they need rr + ct-native-replay; they run in"
    echo "  cross-repo-tests.yml rr-backend-tests (scripts/run-cross-repo-tests.sh origin-rr)"
  fi
  # A lane that runs with graceful skipping off names, in one file, the tests
  # whose tools it does not provide (ci/test/non-gui-not-provided.linux.txt);
  # each is excluded by name and listed here as NOT RUN with where it runs.
  # The list names both crates' tests and nextest refuses a `binary()` that
  # matches none of the crate's binaries, so each crate's run is handed only
  # its own entries: the filter is told which tests directory it is for.
  not_provided=""
  if [ -n "${CODETRACER_TEST_LANE_NOT_PROVIDED:-}" ]; then
    not_provided="$(cd ../.. && realpath "$CODETRACER_TEST_LANE_NOT_PROVIDED")"
    filter="$filter and ($(bash ../../ci/lib/not-provided-filter.sh "$not_provided" "$PWD/tests"))"
  fi
  {{rqt}} cargo nextest run --release --no-fail-fast --test '*' -E "$filter"
  # The replay-server path, reported by cargo for the same reason as the
  # session-manager's above: libs/jsbound's e2e test drives it.
  replay_server="$({{rqj}} cargo build --release --bin replay-server --message-format=json-render-diagnostics \
    | jq -r 'select(.reason == "compiler-artifact" and .executable != null) | .executable' | tail -n 1)"
  popd
  if [ ! -x "$replay_server" ]; then
    echo "error: cargo build of replay-server reported no executable" >&2
    exit 1
  fi
  # `libs/jsbound`: the JS boundary log's encoder, strict decoder and the
  # `ct-jsbound` assembler, with the byte vectors shared with
  # codetracer-js-recorder. Its e2e test opens an assembled boundary
  # recording with `ct trace info`, i.e. the session-manager and
  # replay-server built above; it fails rather than skips without them.
  ( cd libs/jsbound && JSBOUND_E2E_SESSION_MANAGER="$session_manager" \
      CODETRACER_REPLAY_SERVER_CMD="$replay_server" {{rqt}} cargo nextest run --release --no-fail-fast )
  pushd src/backend-manager
  # The same list, for backend-manager's tests: real_recording_integration's
  # rr tests and the tests that record with ct-mcr fail without tools the
  # non-gui lane does not install, and are excluded here by name. Both
  # backend-manager runs below apply it. The lanes the list names select the
  # same entries with `not-provided-filter.sh --lane <job>`
  # (scripts/run-cross-repo-tests.sh backend-manager-rr, `just
  # test-mcr-dap-flow`), so every test excluded here runs there.
  bm_filter='all()'
  if [ -n "$not_provided" ]; then
    bm_filter="$(bash ../../ci/lib/not-provided-filter.sh "$not_provided" "$PWD/tests")"
  fi
  {{rqt}} cargo nextest run --release --no-fail-fast -E "$bm_filter"
  # mcp_dive_in_fetch_gateway_test needs a running codetracer-ci as its
  # gateway; it is excluded here, by name, and runs through
  # `just t_mcp_dive_in_fetch_sends_token_only_to_gateway` in the sibling
  # codetracer-observability-e2e checkout, which brings one up.
  echo "NOT RUN in this lane: mcp_dive_in_fetch_gateway_test (needs a running codetracer-ci;"
  echo "  codetracer-observability-e2e: just t_mcp_dive_in_fetch_sends_token_only_to_gateway)"
  # daemon_socket_peer_test's t_mcp_daemon_answers_no_peer_of_another_user
  # needs a second user, which it reaches through `sudo -n -u nobody`; it
  # fails, never skips, where that does not work. A lane whose host provides
  # it declares CODETRACER_TEST_SECOND_USER=1 (ci/test/non-gui.sh, Linux leg:
  # the self-hosted Linux runners give the job user passwordless sudo) and
  # runs it here. Anywhere else, such as a developer host without
  # passwordless sudo, it is excluded by name and printed as NOT RUN.
  peer_filter='all()'
  if [ "${CODETRACER_TEST_SECOND_USER:-}" != "1" ]; then
    peer_filter='not (binary(daemon_socket_peer_test) and test(=t_mcp_daemon_answers_no_peer_of_another_user))'
    echo "NOT RUN in this lane (CODETRACER_TEST_SECOND_USER is not 1): daemon_socket_peer_test"
    echo "  t_mcp_daemon_answers_no_peer_of_another_user (needs \`sudo -n -u nobody\`; runs in"
    echo "  codetracer.yml test-non-gui, Linux leg, where ci/test/non-gui.sh declares it)"
  fi
  {{rqt}} cargo nextest run --release --no-fail-fast --run-ignored ignored-only -E "not binary(mcp_dive_in_fetch_gateway_test) and ($peer_filter) and ($bm_filter)" || \
    if [ "$?" = "4" ]; then \
      echo "  (no ignored tests in backend-manager; treating as no-op)"; \
    else \
      exit "$?"; \
    fi
  popd

# Exercise `ct print` end to end against the built `ct` binary.
#
# Covers the JSONL span-manifest path and, since RS-M2, the CTFS span-stream
# path: `ct print` reads a recording's HTTP requests out of the container's
# `spans.dat` and only falls back to a `session_manifest.jsonl` /
# `codetracer_spans.jsonl` sidecar when the container has no stream.
#
# The script FAILS when `src/build-debug-repro/bin/ct` has not been built, so run
# `just build-once` first.  It is deliberately not safe to run in a bare dev
# shell: exiting 0 on a missing binary made "ct print is untested" and
# "ct print works" indistinguishable.  Set CT_PRINT_ALLOW_MISSING=1 to skip it
# locally before a build; it is never set in a CI gate.
test-ct-print:
  #!/usr/bin/env bash
  set -e
  ./tests/test_ct_print.sh

# Run the complete API directory, so newly added pytest files join the gate.
test-python-api:
  #!/usr/bin/env bash
  set -euo pipefail
  source ci/lib/codetracer-home.sh
  # On Linux the recipe runs again inside a sandbox over the user's state, so
  # only its own writes can fail it (ci/lib/codetracer-home.sh).
  ct_user_state_stage_sandbox python-api bash "$0" || :
  ct_export_scratch_codetracer_home python-api
  trap '_ct_rc=$?; ct_remove_scratch_codetracer_home python-api; ct_user_state_guard_exit python-api "$_ct_rc"' EXIT
  cd python-api
  python3 -m pytest -q tests

test-python-api-gate:
  bash ci/test/python-api-gate-test.sh

# Run all non-GUI tests.
# test-frontend-js needs npm-installed jsdom (available after the build, not in bare nix shell).
# test-python-recorder needs a built ct binary.
# Both are skipped here; they run in their own CI steps or via dev builds.
#
# EVERY LANE RUNS, AND THE AGGREGATE FAILS IF ANY OF THEM DID.
#
# This body used to be `set -e` plus a straight sequence of `just <lane>`
# calls, which meant the FIRST failing lane aborted it and the remaining six
# never ran at all.  This is the `test-non-gui` CI job (ci/test/non-gui.sh
# execs `just test` inside the dev shell), so the cost of that was one full
# round trip of CI — nix dev-shell startup included — per broken lane, and no
# point at which anyone could see how much was actually broken.
#
# ci/lib/run-just-lanes.sh runs them all and then names every failure.  It does
# not weaken any lane: each still runs the same recipe, each exit status is
# still load-bearing, and `just test` still exits non-zero if any lane failed.
test:
  #!/usr/bin/env bash
  set -uo pipefail
  # A genuine capability gate, not a hidden failure: the cross-repo tests need
  # a checkout of codetracer-native-backend, and ci/test/non-gui.sh explicitly
  # sets CODETRACER_RR_BACKEND_PATH= so they do not run in this CI job.  When
  # the path IS set the lane joins the list below, so it aggregates exactly
  # like every other lane — it cannot be silently skipped once chosen, and its
  # failure fails `just test`.
  if [ -n "${CODETRACER_RR_BACKEND_PATH:-}" ]; then
    echo "codetracer-native-backend detected — cross-repo tests included"
    set -- cross-test
  else
    echo "CODETRACER_RR_BACKEND_PATH not set — skipping cross-repo tests"
    set --
  fi
  # THE LANE NAMES ARE LITERAL ARGUMENTS ON THIS INVOCATION, and that is
  # load-bearing beyond style.  They used to be built up in a bash array, which
  # made them invisible to `ci/test/shell-gate-coverage.sh`: its walk reaches a
  # recipe only through a name it can SEE, and an array element is not one.
  # `scripts/test-build-alignment.sh` and `ci/test/sibling-backend-path-test.sh`
  # were reachable through nothing else, so converting this recipe off a
  # dependency list orphaned them (merge a4681be7, job 102285037564).  Both were
  # still RUNNING the whole time — the walk had gone blind, not the coverage —
  # but a reachability guard that cannot see a live edge is exactly the defect
  # this recipe's own aggregate exists to prevent.  Keep them literal here.
  #
  # `test-sibling-cargo-locks` runs AFTER `test-rust` on purpose. It resolves
  # both Cargo.locks offline, from the local registry index, and on a fresh CI
  # runner nothing has filled that index until `test-rust` builds the crates;
  # placed earlier it would SKIP there and verify nothing.
  bash ci/lib/run-just-lanes.sh test \
    test-build-alignment \
    test-build-once-platform-lock \
    test-provision-flake-only-siblings \
    test-check-platform-lock-pins \
    test-build-once-repro-selection \
    test-build-once-shared-runquota-daemon \
    test-build-freshness \
    test-plat37-shim-gate \
    test-gpui-shim-staging \
    test-flake-pin-alignment \
    test-reprobuild-dependency-pins \
    test-pinned-repro-sibling-recipes \
    test-reprobuild-catalog-coverage \
    test-dev-env-flake-metadata \
    test-dev-env-sibling-overrides-lock \
    test-flake-lock-node-dates \
    test-npm-install-yarn-lock \
    test-python-version-alignment \
    test-python-api-gate \
    test-python-api \
    test-sibling-backend-path \
    test-user-state-sandbox-runquota \
    test-agent-api-contract \
    test-rust \
    test-sibling-cargo-locks \
    test-config-schema \
    test-nimsuggest \
    "$@"

# Run all GUI tests headlessly against an already-built CodeTracer binary.
[positional-arguments]
test-gui-prebuilt *args:
  #!/usr/bin/env bash
  set -e
  export CODETRACER_ELECTRON_ARGS="${CODETRACER_ELECTRON_ARGS:---no-sandbox --no-zygote --disable-gpu --disable-gpu-compositing --disable-dev-shm-usage}"

  case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*|*_NT*|Darwin)
      # Windows and macOS: no Xvfb needed; Electron uses the native display
      # server (Win32 / Cocoa).  There is no Xvfb in the macOS dev shell at
      # all, and Chromium on Darwin ignores $DISPLAY, so the branch below
      # would have started nothing and then exported a $DISPLAY pointing at
      # an X server that does not exist.  `test-e2e` exempts Darwin from its
      # $DISPLAY precondition for the same reason; this keeps the two in step.
      just test-e2e "$@"
      ;;
    *)
      # Linux: start a persistent Xvfb so Playwright/Electron tests have a display.
      # Started through the shared helper, which waits for the display to
      # answer instead of sleeping (scripts/lib/own-xvfb.sh).
      . "{{justfile_directory()}}/scripts/lib/own-xvfb.sh"
      trap "own_xvfb_stop" EXIT
      own_xvfb_start -screen 0 1920x1080x24 -nolisten tcp || exit 1

      just test-e2e "$@"
      ;;
  esac

# Run all GUI tests headlessly (TypeScript Playwright e2e suite).
# On Linux, uses a virtual display (Xvfb) — same as CI.
# On Windows, no virtual display is needed; Electron runs natively.
# For visible windows on your desktop, use `just test-gui-visible` instead.
#
# `build-once` runs as a prereq so the rebuilt frontend + replay-server are
# fresh before tests launch — without this, db-backend / Nim frontend
# changes that haven't been compiled silently produce stale-binary test
# failures (see task #317 + the May 19→20 staleness incident that produced
# the "ct-mcr binary not found" Cluster B failure).
[positional-arguments]
test-gui *args: build-once build-siblings
  just test-gui-prebuilt "$@"

# Assert the Event Log is static across a jump, and that a jump moves only the
# dimming boundary. Reported as "the event log completely disappears after some
# jumps through the call trace"; the contract it checks is
# `GUI/Core-Panes/Event-Log-Pane.md` § "What a move changes, and what it does
# not". Runs against an already-built binary — pair it with `build-once` (or
# use `test-gui`) if the frontend has changed.
#
# Kept as its own recipe because the two assertions are cheap, they fail for
# distinct reasons (a rebuilt row set vs. a mis-placed dimming boundary), and
# the row-identity assertion is the one that catches ANY future silent rebuild
# of the pane, not just the vanish that prompted it.
[positional-arguments]
test-event-log-static *args:
  just test-gui-prebuilt tests/event-log/event_log_is_static_across_jumps.spec.ts "$@"

# H6 (Home-Demo-Screencast) — CODETRACER LAUNCHES THE FLAME UNDER HCR.
#
# `The-Flame-Demo-Spec.md` §2.5: the demo launches the flame client under
# CodeTracer, and attaching to one that is already running is out of scope. The
# order is transport-specific: Linux starts its Unix-socket coordinator before
# the dial-out target; Windows starts its target first, then connects the
# coordinator to the agent's PID-keyed named pipe. This gate drives the
# product's own Build-menu entry through that order: session ready, then three
# edits TYPED into the panel reshape the flame the product started.
#
# The provenance half is asserted against the KERNEL, not against the product's
# own account of itself: procfs on Linux or Win32_Process CIM on Windows says
# the target's parent is the Electron main process, which is itself a descendant
# of the test process and is not the test process. That is what makes the gate
# able to refuse a run in which a harness started the target — which is exactly
# what the `harness-launches` arm does.
#
# Needs the flame demo's prerequisites (`just gdext-hcr` and a session-capable
# `hcr_patch_driver` in `artifacts/h5-driver/`); it FAILS by name rather than
# skipping if one is missing. Runs on Linux and Windows.
[positional-arguments]
test-hcr-launch-under-hcr *args:
  just test-gui-prebuilt tests/hcr-live-edit/flame_launch_under_hcr.spec.ts "$@"

# The same gate's SIX ARMS, followed by the discrimination matrix.
#
# Each arm removes one thing and must produce one named outcome; the matrix then
# requires that no arm's expectation is satisfied by any other arm's run. "All
# arms red" is not that check — H5 shipped two arms that went red for reasons
# neither claimed, and one that passed with its subject absent.
test-hcr-launch-arms *args:
  bash scripts/hcr6-launch-arms.sh {{args}}

# Open the Playwright UI mode against the current desktop session.
# On Linux, requires a running display server ($DISPLAY must be set).
# Accepts optional spec-file arguments to pre-filter the test list.
# `build-once` runs as a prereq so frontend changes are compiled first (task #317).
# Siblings are NOT rebuilt here — run `just build-siblings` first if needed.
[positional-arguments]
test-gui-ui *args: build-once
  #!/usr/bin/env bash
  set -e
  case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*|*_NT*)
      ;;
    *)
      if [ -z "${DISPLAY:-}" ]; then
        echo "Error: \$DISPLAY is not set. Run this from a desktop session." >&2
        exit 1
      fi
      ;;
  esac
  bash "${CODETRACER_REPO_ROOT_PATH}/ci/lib/npm-install.sh" "${CODETRACER_REPO_ROOT_PATH}/src/tests/gui"
  cd "${CODETRACER_REPO_ROOT_PATH}/src/tests/gui"
  npx tsc --noEmit
  # Playwright's --ui mode opens its own browser window using an internal
  # registry lookup that ignores PLAYWRIGHT_BROWSERS_PATH's layout when the
  # revision number embedded in playwright-core doesn't match what the nix
  # package provides.  Build a thin overlay directory with a symlink at the
  # exact revision path playwright-core expects, pointing at the real binary.
  _PW_UI_OVERLAY="$(mktemp -d)"
  _PW_SRC="${PLAYWRIGHT_BROWSERS_PATH:-}"
  if [ -n "$_PW_SRC" ]; then
    # Ask playwright-core which revision it wants.
    _EXPECTED_PATH="$(node -e "process.stdout.write(require('./node_modules/playwright-core').chromium.executablePath())" 2>/dev/null || true)"
    # Glob for the actual nix chrome wrapper (avoids find which may not traverse
    # nix-store directories with --maxdepth reliably).
    _ACTUAL_BIN="$(ls "${_PW_SRC}"/chromium-[0-9]*/*/chrome 2>/dev/null | grep -v headless | head -1 || true)"
    if [ -n "$_EXPECTED_PATH" ] && [ -n "$_ACTUAL_BIN" ]; then
      mkdir -p "$(dirname "$_EXPECTED_PATH" | sed "s|^$_PW_SRC|$_PW_UI_OVERLAY|")"
      ln -sf "$_ACTUAL_BIN" "$(echo "$_EXPECTED_PATH" | sed "s|^$_PW_SRC|$_PW_UI_OVERLAY|")"
      export PLAYWRIGHT_BROWSERS_PATH="$_PW_UI_OVERLAY"
    fi
  fi
  CODETRACER_DEV_TOOLS=0 PLAYWRIGHT_SKIP_VALIDATE_HOST_REQUIREMENTS=true npx playwright test --ui "$@"

# Run GUI tests with windows visible on the current desktop session.
# On Linux, requires a running display server ($DISPLAY must be set).
# On Windows, always works (no $DISPLAY needed).
# `build-once` is a prereq for the same reason as `test-gui` (task #317).
[positional-arguments]
test-gui-visible *args: build-once build-siblings
  #!/usr/bin/env bash
  set -e
  case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*|*_NT*)
      # Windows: no DISPLAY check needed.
      ;;
    *)
      if [ -z "${DISPLAY:-}" ]; then
        echo "Error: \$DISPLAY is not set. Run this from a desktop session." >&2
        exit 1
      fi
      ;;
  esac
  just test-e2e "$@"

# The BROWSER-ONLY stylesheet guards — every surface whose PAINTING has been
# reported broken by a user, in seconds.
#
# None of these needs Electron, a recorded trace, a language recorder or a
# display: each lays a surface's own markup out in a plain Playwright page
# carrying the COMPILED theme stylesheet and measures what the user would see.
#
#   footer-visibility-css-guard  — is every required footer region THERE, and on screen
#   footer-contrast-guard        — is the footer READABLE against its background
#   build-panel-contrast-guard   — is the BUILD output panel readable, in both themes
#
# The first two are complements, and each was written after a regression the
# other could not see: the footer shipped tabs-only three times (b27da3947,
# 51a3e820e, 00fd68b7f) with the colours fine, and shipped every readout at
# 1.22:1 — the user-agent default black on #1b1b1b — with the geometry fine.
#
# WHY THE RECIPE IS NO LONGER CALLED `test-status-bar-guards`. The build panel
# then shipped the SAME defect on a different surface — `.build-output-line`
# and the idle header at 1.42:1 on the web and 1.05:1 under Electron's
# Bootstrap, again because nothing in the ancestry ever declared a `color` —
# and it was found the same way the first two were, by a user looking at the
# screen. Three reports of one shape is a class of defect, not three
# coincidences, and the recipe that catches it should be named for the
# question rather than for the first place it was asked. Adding a surface here
# is now cheaper than writing a new recipe, which is the point.
#
# Deliberately NOT routed through `test-e2e`: that recipe demands $DISPLAY on
# Linux, starts Xvfb via `test-gui-prebuilt`, and builds storybook, none of
# which these need. It is also not given `build-once` as a prereq, so it
# stays usable as a fast local loop — the cost is that it reads whatever
# `src/build-debug-repro/frontend/styles` currently holds, so RUN `just build-once`
# FIRST after editing any `.styl` or you are grading the previous build. CI
# gets this right by construction: it runs after the package is built.
#
# ITS STATIC SIBLING IS `just test-css-token-resolution`, and the two ask
# different questions of the same stylesheets. These three ask whether a
# resolved colour is READABLE, which needs a rendered page. That one asks
# whether the value resolved AT ALL — Stylus emits an unknown identifier
# verbatim, so `color: colors-ui-text-accent` compiles clean and the browser
# drops it. That is a static property of the compiled CSS, so it needs no
# browser and no build: it compiles the stylesheets itself and is therefore
# free of the "grading the previous build" hazard above.
test-css-contrast-guards *args:
  #!/usr/bin/env bash
  set -e
  bash ci/lib/npm-install.sh src/tests/gui
  cd src/tests/gui && \
    npx playwright test tests/status-bar/footer-visibility-css-guard.spec.ts \
                        tests/status-bar/footer-contrast-guard.spec.ts \
                        tests/build/build-panel-contrast-guard.spec.ts \
                        tests/empty-states/empty-state-centring-guard.spec.ts {{args}}

# Run the MCR visual replay regression gate used by CI.
test-visual-replay-gate:
  bash ci/test/visual-replay-gate.sh

# Run the M16 ct-test provider matrix and release-gate checks.
# CI runs this script in the required `ct-test-release-gate` job
# (.github/workflows/codetracer.yml); it needs no recorder siblings.
test-m16-release-gate:
  bash ci/test/m16-release-gate.sh

# Run the cross-language ct-test provider suites (C/C++ GoogleTest/Catch2/CTest,
# M11 native, M12 fallback, JavaScript, Ruby) plus the framework gate tests.
# First builds the native/js/ruby recorder siblings in their own pinned dev
# shells (`direnv exec <repo> just build`, via scripts/build-siblings.sh) so the
# recording tests run against real recorders — a missing/failed required sibling
# fails loudly rather than skipping. Set CT_PROVIDERS_SKIP_SIBLINGS=1 to reuse
# already-built recorders. Run from inside the dev shell (it provides nim plus
# the gtest/catch2/cmake/ninja toolchain and CMAKE_PREFIX_PATH / CT_TEST_C{C,XX}
# the C/C++ providers need). See ci/test/ct-providers.sh.
# CI runs this script in the required `ct-test-providers` job
# (.github/workflows/codetracer.yml), which checks the recorder siblings out
# via setup-dev-env first.
test-ct-providers:
  bash ci/test/ct-providers.sh

# Verify the `codetracer-desktop` component-bundle producer
# (`just build-desktop-component`) against the launcher's real contract:
# the bundle layout the launcher discovers, a byte-identical `capabilities`
# copy, agreement between the capability file's `bin` line and the produced
# filename, an executable core whose reported version matches the bundle's
# `@<ver>`, and a parse of the capability file through the launcher's OWN
# parser (`codetracer-launcher/src/caps.nim`, compiled from the sibling
# checkout).  Needs a built core (`just build-once`), the codetracer-launcher
# sibling, and `nim` on PATH — each missing prerequisite fails loudly rather
# than skipping.  See ci/test/desktop-component-bundle.sh.
test-desktop-component:
  bash ci/test/desktop-component-bundle.sh

# Verify that `resources/codetracer-desktop-capabilities` declares exactly the
# file extensions the core can actually record.  The expected set is recomputed
# from the production tables themselves
# (`src/ct/utilities/language_detection.nim`'s LANGS +
# `src/ct/trace/recorder_dispatch.nim`) by a checker compiled against them, so
# it cannot drift; both directions are enforced (nothing declared that the core
# cannot record, nothing recordable left undeclared — the `.js` routing bug).
# Five mutation scenarios prove the check has teeth, and the built core's
# `ct-describe-commands` file-types are compared against the same lists.  Needs
# `nim` on PATH and a built core (`just build-once`); a missing -- or stale --
# prerequisite fails loudly with a named remedy rather than skipping.
# See ci/test/desktop-capabilities-dispatch.sh.
test-desktop-capabilities:
  bash ci/test/desktop-capabilities-dispatch.sh

# End-to-end launcher <-> recorder compatibility gate: `ct record sample.py`
# driven through the REAL `ct` launcher binary, which routes from the
# codetracer-desktop capability file into the real desktop core, which
# dispatches the real recorder, whose CTFS trace is decoded and asserted with
# `ct-print` from codetracer-trace-format-nim.  This is the only gate that
# covers hop 1 (the launcher's router); `just test-ct-providers` drives the
# core directly and never sees it.  Scenarios, samples and expected trace
# shape all come from the recorder repo's own contract fixture
# (<recorder>/cross-repo/launcher-compat.yml), so a recorder that changes its
# CLI or handled extensions has to update that file in the same change.
# Needs the codetracer-launcher and recorder siblings, a built core
# (`just build-once`) and `ct-print`; every missing prerequisite fails loudly
# rather than skipping.  See ci/test/launcher-recorder-e2e.sh.
test-launcher-recorder-e2e recorder="codetracer-python-recorder" lang="python":
  bash ci/test/launcher-recorder-e2e.sh {{recorder}} {{lang}}

# Verify the CI WIRING of the gate above, which no linter covers: `actionlint`
# does not check a caller's `with:`/`secrets:` against a reusable workflow's
# declared `inputs:`, so a misspelled key that also leaves a required input
# unpassed lints clean and fails at run time.  This EXTRACTS the reusable
# workflow's "Plan the workspace layout" script from the YAML and RUNS it under
# each caller's `github.repository`, proving the triggering repo is never
# listed as its own sibling (`clone-siblings` would `rm -rf` the primary
# checkout), that every sibling entry is bare so its revision comes from the
# per-commit workspace lock, and that `.github/sibling-repos` declares every
# name the workflow can emit, and that the primary `actions/checkout` still
# pins the repo under test to the caller's `github.sha` expression -- since
# LRC-6 dropped the `*-ref` inputs, that one line IS the repo-under-test
# guarantee.  Fourteen mutations of real wiring, each of which must be
# rejected, plus a positive control, keep the checker itself honest.
# Stock bash: no Nix, no dev shell, no network.
# See ci/test/launcher-recorder-e2e-workflow-test.sh.
test-launcher-recorder-e2e-wiring:
  bash ci/test/launcher-recorder-e2e-workflow-test.sh

# The PHP recorder's downstream lane: RUNS php-recorder-downstream.yml's plan
# step under good and bad callers and revisions and its "predates this lane"
# refusal against fixture checkouts, checks the caller's `with:` against the
# declared inputs (when ../codetracer-php-recorder is present), and rejects a
# set of mutations of the workflow, with a positive control. Stock bash.
# See ci/test/php-recorder-downstream-workflow-test.sh.
test-php-recorder-downstream-wiring:
  bash ci/test/php-recorder-downstream-workflow-test.sh

# codetracer-image-diff's downstream lane: RUNS image-diff-downstream.yml's
# plan step under good and bad callers and revisions and its "predates this
# lane" refusal against fixture checkouts, checks the caller's `with:` against
# the declared input (when ../codetracer-image-diff is present), runs the
# driver's refusals that need no dev shell, and rejects a set of mutations of
# the workflow, with a positive control. Stock bash.
# See ci/test/image-diff-downstream-workflow-test.sh.
test-image-diff-downstream-wiring:
  bash ci/test/image-diff-downstream-workflow-test.sh

# Verify that a FAILED sibling build prints the tail of its own build log, both
# in scripts/build-siblings.sh's summary and in the launcher<->recorder
# driver's failure path, and still fails.  Stock bash; `repro` and `just` are
# stubbed.  See ci/test/sibling-build-failure-test.sh.
test-sibling-build-failure-report:
  bash ci/test/sibling-build-failure-test.sh

# Verify that `just test-frontend-units` provisions the three tools the
# `cross-process-three-trace` recording is produced with (ct-instrument,
# session-manager, a built codetracer-js-recorder), that
# scripts/build-siblings.sh can build ct-instrument at all, and that a missing
# or unbuildable sibling fails the recipe by name.  Stock bash and jq; `repro`,
# `cargo`, `npm` and `just` are stubbed.  See
# ci/test/frontend-units-cross-process-provisioning-test.sh.
test-frontend-units-provisioning:
  bash ci/test/frontend-units-cross-process-provisioning-test.sh

# Verify the DECODED-TRACE reasoning of the gate above, which the gate itself
# can only exercise after a launcher, a built core, a recorder and `ct-print`
# are all in place.  The trace-shape discrimination, the empty-recording guard,
# the `functions`/`event_type` lookups, the recorded-payload search and the
# `noext` routing key are pure functions of a `ct-print` document, so this
# drives them -- the shipped functions, extracted from the shipped files --
# against codetracer-trace-format-nim's own REAL `ct-print --full` goldens for
# both trace families.  It is what pins the two facts the shape-aware guard
# exists for: `ct-print` reports a correct native MCR recording as
# `counts.steps: 0` / `counts.calls: 0` (so the v4 predicate rejects it) and as
# `counts.io_events: 0` (so a native predicate must NOT require that key).  It
# also re-validates every recorder contract fixture checked out beside this
# repo, so a schema change cannot silently invalidate a green edge's fixture.
# Twelve internal mutations plus a positive control.  Needs the
# codetracer-trace-format-nim sibling; a missing one is a hard failure.
# Stock bash: no Nix, no dev shell, no network.
# See ci/test/launcher-recorder-decode-test.sh.
test-launcher-recorder-decode:
  bash ci/test/launcher-recorder-decode-test.sh

make-quick-mr name message:
  # EXPECTS changes to be manually added with `git add`
  # before running!
  git checkout -b {{name}} || true # ok if already existing
  git commit -m "{{message}}"
  git push -u origin {{name}} -o merge_request.create -o merge_request.target=master
  # if we decide to use glab
  # https://docs.gitlab.com/ee/integration/glab/
  # glab mr create -t "{{message}}" --description "" --web

findtmp:
  #!/usr/bin/env bash
  if [ "$(uname)" = "Darwin" ]; then
    echo "$HOME/Library/Caches/com.codetracer.CodeTracer"
  else
    # Works on both Linux (/tmp) and Windows (uses $TEMP/$TMP env vars)
    echo "${TEMP:-${TMP:-${TEMPDIR:-${TMPDIR:-/tmp}}}}/codetracer"
  fi

clean-logs:
  #!/usr/bin/env bash
  TTMP=$(just findtmp) ; \
  rm -rf $TTMP/

archive-logs pid_or_current_or_last:
  #!/usr/bin/env bash
  TTMP=$(just findtmp) ; \
  export pid=$(just pid {{pid_or_current_or_last}}) ; \
  zip -r codetracer-logs-{{pid_or_current_or_last}}.zip $TTMP/run-${pid}

log-file pid_or_current_or_last kind process="default" instance_index="0":
  #!/usr/bin/env bash
  # first argument can be either `current`, `last` or a pid number
  # `kind` can be one of
  #   task_process, scripts, index, rr_gdb_raw or dispatcher
  if [[ "{{kind}}" == "dispatcher" ]]; then \
    export ext="log"; \
  elif [[ "{{kind}}" == "task_process" ]]; then \
    export ext="log"; \
  elif [[ "{{kind}}" == "scripts" ]]; then \
    export ext="log"; \
  elif [[ "{{kind}}" == "index" ]]; then \
    export ext="log"; \
  elif [[ "{{kind}}" == "frontend" ]]; then \
    export ext="log"; \
  elif [[ "{{kind}}" == "virtualization" ]]; then \
    export ext="log"; \
  elif [[ "{{kind}}" == "db-backend" ]]; then \
    export ext="log"; \
  else \
    export ext="txt"; \
  fi; \
  if [[ "{{process}}" == "default" ]]; then \
    export actual_process={{kind}}; \
  else \
    export actual_process={{process}}; \
  fi; \
  export pid=$(just pid {{pid_or_current_or_last}}); \
  TTMP=$(just findtmp) ; \
  if [[ "{{kind}}" == "workers" ]]; then \
    echo "$TTMP/run-${pid}/processes.txt"; \
  else \
    echo "$TTMP/run-${pid}/{{kind}}_${actual_process}_{{instance_index}}.${ext}"; \
  fi;

# expected `run_name_or_last` as `run-<run-pid>` or `last`
log name="ct-native-replay" worker_kind="stable" index="0" codetracer_tmp_dir="" run_name_or_last="last":
  #!/usr/bin/env bash
  if [ "{{codetracer_tmp_dir}}" == "" ]; then
    tmpdir=$(just findtmp)
  else
    tmpdir={{codetracer_tmp_dir}}
  fi

  cat $tmpdir/{{run_name_or_last}}/{{name}}-{{worker_kind}}-{{index}}.log

# expected `run_name_or_last` as `run-<run-pid>` or `last`
log-db-backend codetracer_tmp_dir="" run_name_or_last="last":
  #!/usr/bin/env bash
  if [ "{{codetracer_tmp_dir}}" == "" ]; then
    tmpdir=$(just findtmp)
  else
    tmpdir={{codetracer_tmp_dir}}
  fi

  cat $tmpdir/{{run_name_or_last}}/db-backend.log

# old version in vim:
#
# log pid_or_current_or_last kind process="default" instance_index="0":
#   export log_file_path=$(just log-file {{pid_or_current_or_last}} {{kind}} {{process}} {{instance_index}}); \
#   vim \
#     -c ":term ++open cat ${log_file_path}" \
#     -c "wincmd j" -c "q"
#   # (move to non-terminal pane down and close it)

tail pid_or_current_or_last kind process="default" instance_index="0":
  export log_file_path=$(just log-file {{pid_or_current_or_last}} {{kind}} {{process}} {{instance_index}}); \
  tail -f ${log_file_path}

build-nix:
  ci/lib/build-quietly.sh "the codetracer package" nix build --print-build-logs '.?submodules=1#codetracer' --show-trace --keep-failed

attic-push-nix-package:
  attic push ${ATTIC_CACHE:?} $(nix build --print-out-paths ".?submodules=1#codetracer")

attic-push-devshell:
  attic push ${ATTIC_CACHE:?} $(nix build --print-out-paths .#devShells.x86_64-linux.default)

reset-db:
  rm -rf ~/.local/share/codetracer/trace_index.db

clear-local-traces:
  rm -rf ~/.local/share/codetracer

pid pid_or_current_or_last:
  #!/usr/bin/env bash
  # argument can be either `current`, `last` or a pid number
  if [[ "{{pid_or_current_or_last}}" == "current" ]]; then \
    echo $(ps aux | grep src/build-debug-repro/bin/ct | head -n 1 | awk '{print $2}') ; \
  elif [[ "{{pid_or_current_or_last}}" == "last" ]]; then \
    TTMP=$(just findtmp) ; \
    echo $(cat $TTMP/last-start-pid) ; \
  else \
    echo {{pid_or_current_or_last}} ; \
  fi

log-task pid_or_current_or_last task-id:
  # argument can be either `current`, `last` or a pid number
  export pid=$(just pid {{pid_or_current_or_last}}) ; \
  python3 src/tools/log_task.py ${pid} {{task-id}}

log-event pid_or_current_or_last event-id:
  #!/usr/bin/env bash
  # argument can be either `current`, `last` or a pid number
  export pid=$(just pid {{pid_or_current_or_last}}) ; \
  TTMP=$(just findtmp) ; \
  cat $TTMP/run-${pid}/events/{{event-id}}.json

log-result pid_or_current_or_last task-id:
  #!/usr/bin/env bash
  # argument can be either `current`, `last` or a pid number
  export pid=$(just pid {{pid_or_current_or_last}}) ; \
  TTMP=$(just findtmp) ; \
  cat $TTMP/run-${pid}/results/{{task-id}}.json

log-args pid_or_current_or_last task-id:
  #!/usr/bin/env bash
  # argument can be either `current`, `last` or a pid number
  export pid=$(just pid {{pid_or_current_or_last}}) ; \
  TTMP=$(just findtmp) ; \
  cat $TTMP/run-${pid}/args/{{task-id}}.json


# " (artiffical comment to fix syntax highlighting)

test-valid-trace trace_dir:
  cd src/db-backend && \
    env CODETRACER_VALID_TEST_TRACE_DIR={{trace_dir}} cargo nextest run --run-ignored ignored-only manual_valid_trace
# no need to cd back: i assume and manual use shows
# just probably runs this in a subshell(or at least it doesn't seem to affect
# our callsite)

stop:
  killall -9 virtualization-layers db-backend node .electron-wrapped || true
  killall -9 electron || true
  killall -9 backend-manager || true
  killall -9 ct-native-replay || true

reset-config:
  rm --force  ~/.config/codetracer/.config.yaml && \
    mkdir -p ~/.config/codetracer/ && \
    cp -r src/config/default_config.yaml ~/.config/codetracer/.config.yaml

# Clear every persisted layout artifact and reseed the bundled default.
#
# The auto-hide strip is a SECOND persisted file (#608 gave it a real handler
# and a restore path), and `default_layout.json.broken` is the quarantined copy
# a failed repair leaves behind.  Both must be cleared here — a `reset-layout`
# that leaves a stale auto-hide state behind would restore panels the reseeded
# layout knows nothing about, which is the class of inconsistency #608 was
# reported for in the first place.
reset-layout:
  rm --force  ~/.config/codetracer/default_layout.json \
              ~/.config/codetracer/default_edit_layout.json \
              ~/.config/codetracer/default_layout.json.broken \
              ~/.config/codetracer/default_edit_layout.json.broken \
              ~/.config/codetracer/auto_hide_state.json && \
    mkdir -p ~/.config/codetracer/ && \
    cp -r src/config/default_layout.json ~/.config/codetracer/default_layout.json

# Cross-repo API contract: the `nim-agents` / `nim-acp` surface `ct` is built
# against. Compiles the exact calls `src/ct/review_session.nim` makes, so a
# sibling checkout at a revision that predates them fails in seconds with a
# named remedy, instead of as a type mismatch fifteen minutes into a full `ct`
# build that blames the caller. See the module header for why it asserts
# signatures rather than behaviour.  Runs through the shared lane runner, so its
# verdict is scored like every other runner-owned lane's: exit status before the
# [OK]/[FAILED] tally, a scratch CODETRACER_HOME, a per-checkout nimcache.
test-agent-api-contract:
  bash ci/lib/run-nim-test-lane.sh agent-api-contract

# originally by Pavel/Dimo in ci.sh; the check itself now lives in
# ci/test/nimsuggest-check.sh so `just test` and ci/lint/nim.sh share one
# implementation and one diagnosis.
#
# That script distinguishes the two things this check can mean. It fails (1)
# only when nimsuggest works on a file CodeTracer did not write but not on
# src/lsp.nim — the chronicles/distinct-type regression this check has always
# been for. When nimsuggest is broken for the whole project it returns 78, and
# this recipe reports that loudly and exits 0, because a known upstream crash
# must not stop `just test` from running everything after it. ci/lint/nim.sh
# reads the same 78 and records the step as QUARANTINED.
test-nimsuggest:
  #!/usr/bin/env bash
  rc=0
  ./ci/test/nimsuggest-check.sh || rc=$?
  if [ "$rc" -eq 78 ]; then
    echo
    echo "note: the nimsuggest check is QUARANTINED (upstream crash, see above)."
    echo "      It is not failing 'just test'. It re-arms itself automatically."
    exit 0
  fi
  exit "$rc"

# BPF monitor unit tests — exercises JSON parsing, timestamp conversion,
# and event accumulation without needing bpftrace or root access.
test-bpf-monitor:
  nim c -r --hints:off --warnings:off -d:ssl -d:useOpenssl3 --mm:refc --nimcache:"$(ci/lib/nim-cache-root.sh)/bpf_monitor_test" src/ct/ci/bpf_monitor_test.nim

# BPF integration tests — requires a capabilities-aware bpftrace binary
# and the bpftrace-collection.bt script from the codetracer-ci sibling repo.
# Skips gracefully if prerequisites are not met.
# Run `just developer-setup` first to set up bpftrace capabilities.
#
# NOTE: bpftrace 0.24.x has a hardcoded geteuid()==0 check, so these tests
# require either passwordless sudo or a patched bpftrace build. They will
# skip with a diagnostic message when the prerequisite is not met.
test-bpf-integration:
  nim c -r --hints:off --warnings:off -d:ssl -d:useOpenssl3 --mm:refc --nimcache:"$(ci/lib/nim-cache-root.sh)/bpf_integration_test" src/ct/ci/bpf_integration_test.nim

# Grant BPF capabilities to the ct binary after (re)compilation.
# Requires the sudoers rule installed by `just developer-setup`.
# Silently skips if the sudoers rule is not present or if not on Linux.
setcap-bpf:
  #!/usr/bin/env bash
  set -euo pipefail
  if [ "$(uname)" != "Linux" ]; then
    exit 0
  fi
  CT_BIN="${CODETRACER_BUILD_DIR:-$(pwd)/src/build-debug-repro}/bin/ct"
  if [ ! -f "$CT_BIN" ]; then
    exit 0
  fi
  # codetracer-setcap is a single-purpose helper installed by the NixOS
  # developer-bpf module. It runs setcap with hardcoded caps on the ct binary.
  if ! command -v codetracer-setcap &>/dev/null; then
    echo "Note: codetracer-setcap not found — run 'just developer-setup' or import the NixOS module." >&2
    exit 0
  fi
  # sudo -n = non-interactive (fails immediately if password is needed).
  # Resolve to the full Nix store path — sudo matches the sudoers rule
  # against the real path, not the /run/current-system/sw/bin symlink.
  SETCAP_REAL="$(readlink -f "$(command -v codetracer-setcap)")"
  if sudo -n "$SETCAP_REAL" 2>/dev/null; then
    echo "BPF capabilities set on $CT_BIN"
  else
    echo "Note: passwordless setcap not available — run 'just developer-setup' to enable." >&2
  fi

# Build BPF programs from C source to .bpf.o ELF objects.
# Requires clang and libbpf headers (both available in the Nix dev shell).
build-bpf-programs:
  #!/usr/bin/env bash
  set -euo pipefail
  LIBBPF_PATH=$(nix build nixpkgs#libbpf --no-link --print-out-paths 2>/dev/null)
  mkdir -p src/build-debug-repro/share
  clang -target bpf -D__TARGET_ARCH_x86 \
    -I src/bpf-monitor -I "$LIBBPF_PATH/include" \
    -O2 -g \
    -c src/bpf-monitor/monitor.bpf.c \
    -o src/build-debug-repro/share/monitor.bpf.o
  echo "Built src/build-debug-repro/share/monitor.bpf.o"

# Native BPF monitor unit tests — exercises ring buffer event processing,
# struct layout verification, and environment deduplication without BPF.
test-bpf-native:
  #!/usr/bin/env bash
  set -euo pipefail
  LIBBPF_PATH=$(nix build nixpkgs#libbpf --no-link --print-out-paths 2>/dev/null)
  nim c -r --hints:off --warnings:off -d:ssl -d:useOpenssl3 --mm:refc \
    --passC:"-I$LIBBPF_PATH/include" \
    --passL:"-L$LIBBPF_PATH/lib" --passL:"-lbpf" --passL:"-lelf" --passL:"-lz" \
    --nimcache:"$(ci/lib/nim-cache-root.sh)/bpf_monitor_native_test" \
    src/ct/ci/bpf_monitor_native_test.nim

# Native BPF E2E integration tests — drives the ct binary with
# --monitor-processes and verifies that BPF monitoring starts, captures
# process events, and reports them to a mock CI backend.
# Requires: build-once + build-bpf-programs + developer-setup.
# The test binary does NOT need BPF caps — it spawns the ct binary which
# already has them from the post-build setcap step or `just setcap-bpf`.
test-bpf-native-integration:
  #!/usr/bin/env bash
  set -euo pipefail
  nim c --hints:off --warnings:off --mm:refc \
    --nimcache:"$(ci/lib/nim-cache-root.sh)/bpf_native_integration_test" \
    src/ct/ci/bpf_native_integration_test.nim
  LD_LIBRARY_PATH="${CT_LD_LIBRARY_PATH:-${CODETRACER_LD_LIBRARY_PATH:-}}" \
    src/ct/ci/bpf_native_integration_test

# Run all BPF-related tests (unit + native + integration).
#
# This was a DEPENDENCY LIST — `test-bpf: test-bpf-monitor test-bpf-native
# test-bpf-native-integration test-bpf-integration` — and `just` aborts the
# whole invocation at the first dependency that exits non-zero, so three of the
# four lanes went unreported whenever the first one broke.  That is not a
# `set -e` artefact and no shell flag fixes it; the only fix is to stop
# expressing the aggregate as a dependency list.  The four lanes still run in
# the same order (they share the built `ct` binary and the BPF programs), each
# still fails on its own terms, and `just test-bpf` still exits non-zero if any
# of them did — it now names all of them rather than only the first.
test-bpf:
  #!/usr/bin/env bash
  set -uo pipefail
  bash ci/lib/run-just-lanes.sh test-bpf \
    test-bpf-monitor \
    test-bpf-native \
    test-bpf-native-integration \
    test-bpf-integration

# ===========================
# trace folder helpers

trace-folder program_pattern:
  ct trace-metadata --program={{program_pattern}} | jq --raw-output .outputFolder # no quotes around string, important for tree

trace-folder-for-id trace_id:
  ct trace-metadata --id={{trace_id}} | jq --raw-output .outputFolder # no quotes around string, important for tree

tree-trace-folder program_pattern:
  tree $(just trace-folder {{program_pattern}})

tree-trace-folder-for-id trace_id:
  tree $(just trace-folder-for-id {{trace_id}})

ls-trace-folder program_pattern:
  ls -alh $(just trace-folder {{program_pattern}})

ls-trace-folder-for-id trace_id:
  ls -alh $(just trace-folder-for-id {{trace_id}})

# we can't have a `just cd..` command, as just recipes seem to run as child processes,
# so they can't change the current directory
# https://github.com/casey/just/issues/1261#issuecomment-1177155928

# end of trace folder helpers
# ===========================

# ====
# e2e helpers

test-acp-notifications:
  #!/usr/bin/env bash
  set -euo pipefail
  source ci/lib/codetracer-home.sh
  # On Linux the recipe runs again inside a sandbox over the user's state, so
  # only its own writes can fail it (ci/lib/codetracer-home.sh).
  ct_user_state_stage_sandbox acp-notifications bash "$0" || :
  ct_export_scratch_codetracer_home acp-notifications
  notification_test="$(mktemp "${TMPDIR:-/tmp}/codetracer-acp-notifications.XXXXXX.js")"
  sessions_test="$(mktemp "${TMPDIR:-/tmp}/codetracer-acp-sessions.XXXXXX.js")"
  git_changes_test="$(mktemp "${TMPDIR:-/tmp}/codetracer-acp-git-changes.XXXXXX.js")"
  trap '_ct_rc=$?; rm -f "$notification_test" "$sessions_test" "$git_changes_test"; ct_remove_scratch_codetracer_home acp-notifications; ct_user_state_guard_exit acp-notifications "$_ct_rc"' EXIT
  nim js -d:nodejs -d:server -d:chronicles_enabled=off \
    --out:"$notification_test" src/frontend/tests/acp_notification_test.nim
  node "$notification_test"
  # `ct host`'s clients each keep their own ACP sessions (CLI/ct/host.md,
  # "Sessions are isolated").
  nim js -d:nodejs -d:server -d:chronicles_enabled=off \
    --out:"$sessions_test" src/frontend/tests/acp_sessions_per_client_test.nim
  node "$sessions_test"
  # The agent pane's git change detection: exactly the files whose content
  # changed, read without writing the user's index. Needs `git` on PATH.
  nim js -d:nodejs -d:server -d:chronicles_enabled=off \
    --out:"$git_changes_test" src/frontend/tests/acp_git_visible_changes_test.nim
  node "$git_changes_test"

test-frontend-js:
  #!/usr/bin/env bash
  set -e
  # A scratch CODETRACER_HOME for every suite below and anything it spawns
  # (src/common/ct_home.nim): no suite reads or writes the developer's config,
  # trace index or recordings. The JS backend has no force-imported isolation
  # module, so this recipe is where the variable comes from.
  source ci/lib/codetracer-home.sh
  # On Linux the recipe runs again inside a sandbox over the user's state, so
  # only its own writes can fail it (ci/lib/codetracer-home.sh).
  ct_user_state_stage_sandbox frontend-js bash "$0" || :
  ct_export_scratch_codetracer_home frontend-js
  nim_sourcemap_test="$(mktemp "${TMPDIR:-/tmp}/codetracer-nim-sourcemap-test.XXXXXX.js")"
  nim_c_listing_test="$(mktemp "${TMPDIR:-/tmp}/codetracer-nim-c-listing-test.XXXXXX.js")"
  frontend_lang_test="$(mktemp "${TMPDIR:-/tmp}/codetracer-frontend-lang-test.XXXXXX.js")"
  scratchpad_dispatch_test="$(mktemp "${TMPDIR:-/tmp}/codetracer-scratchpad-add-dispatch-test.XXXXXX.js")"
  target_axes_js_test="$(mktemp "${TMPDIR:-/tmp}/codetracer-target-axes-js-test.XXXXXX.js")"
  ipc_registry_test="$(mktemp "${TMPDIR:-/tmp}/codetracer-ipc-registry-test.XXXXXX.js")"
  monaco_operations_test="$(mktemp "${TMPDIR:-/tmp}/codetracer-monaco-operations-test.XXXXXX.js")"
  desktop_list_operations_test="$(mktemp "${TMPDIR:-/tmp}/codetracer-desktop-list-operations-test.XXXXXX.js")"
  formatted_source_view_test="$(mktemp "${TMPDIR:-/tmp}/codetracer-formatted-source-view-test.XXXXXX.js")"
  shortcut_presets_test="$(mktemp "${TMPDIR:-/tmp}/codetracer-shortcut-presets-test.XXXXXX.js")"
  shortcut_dialog_test="$(mktemp "${TMPDIR:-/tmp}/codetracer-shortcut-dialog-test.XXXXXX.js")"
  about_dialog_test="$(mktemp "${TMPDIR:-/tmp}/codetracer-about-dialog-test.XXXXXX.js")"
  debug_toolbar_tooltips_test="$(mktemp "${TMPDIR:-/tmp}/codetracer-debug-toolbar-tooltips-test.XXXXXX.js")"
  component_registry_binding_test="$(mktemp "${TMPDIR:-/tmp}/codetracer-component-registry-binding-test.XXXXXX.js")"
  component_ids_across_sessions_test="$(mktemp "${TMPDIR:-/tmp}/codetracer-component-ids-across-sessions-test.XXXXXX.js")"
  ci_log_tab_wiring_test="$(mktemp "${TMPDIR:-/tmp}/codetracer-ci-log-tab-wiring-test.XXXXXX.js")"
  stop_command_test="$(mktemp "${TMPDIR:-/tmp}/codetracer-stop-command-test.XXXXXX.js")"
  caption_pie_test="$(mktemp "${TMPDIR:-/tmp}/codetracer-caption-pie-test.XXXXXX.js")"
  run_to_cursor_test="$(mktemp "${TMPDIR:-/tmp}/codetracer-run-to-cursor-test.XXXXXX.js")"
  html_sinks_probe="$(mktemp "${TMPDIR:-/tmp}/codetracer-html-sinks-probe.XXXXXX.js")"
  # htmlSinks.test.mjs writes this file when it has run to its end. The exit
  # trap fails the lane and names the suite while the file is still empty, so
  # neither a suite that stops the recipe before it (`set -e`) nor a stop
  # part-way through it can let the lane end without its result.
  html_sinks_done="$(mktemp "${TMPDIR:-/tmp}/codetracer-html-sinks-done.XXXXXX")"
  dap_refusal_test="$(mktemp "${TMPDIR:-/tmp}/codetracer-dap-refusal-test.XXXXXX.js")"
  trap '_ct_rc=$?; rm -f "$nim_sourcemap_test" "$nim_c_listing_test" "$frontend_lang_test" "$scratchpad_dispatch_test" "$target_axes_js_test" "$ipc_registry_test" "$monaco_operations_test" "$desktop_list_operations_test" "$formatted_source_view_test" "$shortcut_presets_test" "$shortcut_dialog_test" "$about_dialog_test" "$debug_toolbar_tooltips_test" "$component_registry_binding_test" "$component_ids_across_sessions_test" "$ci_log_tab_wiring_test" "$stop_command_test" "$caption_pie_test" "$run_to_cursor_test" "$html_sinks_probe" "$dap_refusal_test"; if [ ! -s "$html_sinks_done" ]; then echo "test-frontend-js: htmlSinks.test.mjs did not finish with its assertion count right (a suite before it stopped the lane, it stopped part-way, or its count was off), so this lane fails" >&2; _ct_rc=1; fi; rm -f "$html_sinks_done"; ct_remove_scratch_codetracer_home frontend-js; ct_user_state_guard_exit frontend-js "$_ct_rc"' EXIT
  echo "Running Nim Source Map V3 frontend tests..."
  nim -d:nodejs -d:chronicles_enabled=off -d:ctIndex -d:server \
    --out:"$nim_sourcemap_test" js src/frontend/tests/nim_sourcemap_test.nim
  node "$nim_sourcemap_test"
  # Edit mode's View Generated C Source: the main process compiles a Nim file
  # to C with the `nim` on PATH (Generated-Code-Listing.md §13.4).
  echo "Running the desktop's Nim-to-C listing compile tests..."
  nim -d:nodejs -d:chronicles_enabled=off -d:ctIndex -d:server \
    --out:"$nim_c_listing_test" js src/frontend/tests/nim_c_listing_test.nim
  node "$nim_c_listing_test"
  echo "Running frontend language mapping tests..."
  nim -d:nodejs -d:chronicles_enabled=off -d:ctRenderer -d:ctInExtension \
    --out:"$frontend_lang_test" js src/frontend/tests/frontend_lang_test.nim
  node "$frontend_lang_test"
  echo ""
  # The JS half of the four-axis domain types' placement requirement.  The
  # native half is `src/tests/cli/target_axes_test.nim`, in `test-cli-record`.
  # Both are required: `src/common/target_axes.nim` and
  # `src/common/target_assessment.nim` exist to be reachable from EVERY front
  # end, so a build that only succeeds on one backend has not delivered the
  # property.  Compiling is itself part of the assertion -- a stray `std/jsffi`
  # or `os` dependency fails here and nowhere else.
  echo "Running four-axis domain type tests (JS backend)..."
  nim -d:nodejs -d:chronicles_enabled=off -d:ctRenderer -d:ctInExtension \
    --out:"$target_axes_js_test" js src/frontend/tests/target_axes_js_test.nim
  node "$target_axes_js_test"
  echo ""
  echo "Running scratchpad add-to-scratchpad dispatch tests..."
  nim -d:nodejs -d:chronicles_enabled=off -d:ctRenderer -d:ctInExtension \
    --out:"$scratchpad_dispatch_test" js src/frontend/tests/scratchpad_add_dispatch_test.nim
  # `types.nim` installs a `window.data` debugging hook at import time; node
  # has no `window`, so alias it to the global object before loading the
  # bundle.  Nothing else in this test needs a DOM.
  node -e 'globalThis.window = globalThis; require(process.argv[1])' "$scratchpad_dispatch_test"
  echo ""
  # `src/frontend/tests/ipc_registry_test.nim` imports `std/jsffi`, so the C
  # backend refuses it outright ("Module jsFFI is designed to be used with the
  # JavaScript backend").  It ran in no lane at all until this line existed —
  # two real cases over the socket-rebinding path that could not fail a build.
  # The shipped shortcut table binds what it names, and nothing landed in
  # `conflictList` -- where `initShortcutMap` silently DROPS a second claim on
  # a chord, producing an action with no keyboard and a menu item with no hint
  # beside it.  Needs the same `window` alias as the scratchpad suite, for the
  # same `types.nim` reason.
  echo "Running the desktop router's editing-table tests..."
  nim -d:nodejs -d:chronicles_enabled=off -d:ctRenderer -d:ctInExtension \
    --path:src/frontend/viewmodel \
    --out:"$monaco_operations_test" js src/frontend/tests/monaco_operations_test.nim
  node -e 'globalThis.window = globalThis; require(process.argv[1])' "$monaco_operations_test"
  # The desktop router's list table, held to the CUA base the same way:
  # every list row the desktop delivers runs there, or is answered on the
  # status bar (`ui/native_key_operations.desktopAnswerOf`).
  echo "Running the desktop router's list-table tests..."
  nim -d:nodejs -d:chronicles_enabled=off -d:ctRenderer -d:ctInExtension \
    --path:src/frontend/viewmodel \
    --out:"$desktop_list_operations_test" js src/frontend/tests/desktop_list_operations_test.nim
  node -e 'globalThis.window = globalThis; require(process.argv[1])' "$desktop_list_operations_test"

  # The palette's toggle into a minified source's formatted view.
  echo "Running the formatted source view's toggle tests..."
  nim -d:nodejs -d:chronicles_enabled=off -d:ctRenderer -d:ctInExtension \
    --path:src/frontend/viewmodel \
    --out:"$formatted_source_view_test" js src/frontend/tests/formatted_source_view_test.nim
  node -e 'globalThis.window = globalThis; require(process.argv[1])' "$formatted_source_view_test"

  # The preset tables, and the dialog that lists what they resolved to. Same
  # lane and same invocation as the suite above: all three read the SHIPPED
  # `default_config.yaml` through `defaultRendererConfig`, which is a `nim js`
  # target only.
  nim -d:nodejs -d:chronicles_enabled=off -d:ctRenderer -d:ctInExtension \
    --out:"$shortcut_presets_test" js src/frontend/tests/shortcut_presets_test.nim
  node -e 'globalThis.window = globalThis; require(process.argv[1])' "$shortcut_presets_test"

  nim -d:nodejs -d:chronicles_enabled=off -d:ctRenderer -d:ctInExtension \
    --out:"$shortcut_dialog_test" js src/frontend/tests/shortcut_dialog_test.nim
  node -e 'globalThis.window = globalThis; require(process.argv[1])' "$shortcut_dialog_test"
  # The About CodeTracer dialog (`ui/about_dialog`) over the shared About
  # model and the notices the bundle carries (codetracer-pm GUI/About-Dialog.md).
  nim -d:nodejs -d:chronicles_enabled=off -d:ctRenderer -d:ctInExtension \
    --out:"$about_dialog_test" js src/frontend/tests/about_dialog_test.nim
  node -e 'globalThis.window = globalThis; require(process.argv[1])' "$about_dialog_test"
  echo ""
  # The same property one level up, for the debug toolbar: its tooltips must
  # NAME the bound chord rather than restate it.  They used to carry it as a
  # string literal ("Next (F10)"), which the IsoNim DSL paints once and never
  # updates -- correct by coincidence, and free to start lying the moment
  # anyone rebound a key.  Asserts all 13 controls resolve to a chord in the
  # SHIPPED table, and that rebinding one changes the rendered answer.  Same
  # `window` alias, same `types.nim` reason.
  echo "Running debug toolbar tooltip chord tests..."
  nim -d:nodejs -d:chronicles_enabled=off -d:ctRenderer -d:ctInExtension \
    --out:"$debug_toolbar_tooltips_test" js src/frontend/tests/debug_toolbar_tooltips_test.nim
  node -e 'globalThis.window = globalThis; require(process.argv[1])' "$debug_toolbar_tooltips_test"
  echo ""
  # CodeTracer's own agent indicator draws the progress pie: every agent
  # state's role and words (`ui/caption_bar_progress.captionPieOf`), no pie
  # while the agent is idle. Same `window` alias, same `types.nim` reason.
  echo "Running caption progress pie tests..."
  nim -d:nodejs -d:chronicles_enabled=off -d:ctRenderer -d:ctInExtension \
    --out:"$caption_pie_test" js src/frontend/tests/caption_pie_test.nim
  node -e 'globalThis.window = globalThis; require(process.argv[1])' "$caption_pie_test"
  echo ""
  # Every component `registerComponent` is handed must come out bound to its
  # `Data`, including one whose (content, id) slot is already taken -- the
  # singleton factories all build id 0 and publish into `data.ui.<panel>`
  # BEFORE registering, so a rejected duplicate is still what the app renders.
  # Unbound, its first `self.data.<field>` is `null.sessions` in the generated
  # JS: the "statusBaseModel dereferences null: reading 'sessions'" crash.
  # Same `window` alias as the scratchpad suite, same `types.nim` reason.
  echo "Running component registry binding tests..."
  nim -d:nodejs -d:chronicles_enabled=off -d:ctRenderer -d:ctInExtension \
    --out:"$component_registry_binding_test" js src/frontend/tests/component_registry_binding_test.nim
  node -e 'globalThis.window = globalThis; require(process.argv[1])' "$component_registry_binding_test"
  echo ""
  # Issue #835: every tab of a window shares one document, so an editor or
  # unified-diff pane needs an id no OTHER tab uses -- its host is the
  # document-global `editorComponent-<id>` / `unifiedDiffComponent-<id>`.
  # Covers `utils.generateId` and `utils.claimWindowUniqueLayoutIds`, and that
  # the singleton chrome keeps its per-tab id 0. `utils.nim` compiles for node,
  # but its module graph reaches IsoNim's `core/nondet`, which snapshots the
  # page (`location`, viewport, `matchMedia`) as soon as a `window` exists. A
  # bare `window = globalThis` alias has none of that and the suite dies at
  # load, so it runs over jsdom's real page globals instead.
  echo "Running component ids across sessions tests..."
  nim -d:nodejs -d:chronicles_enabled=off -d:ctRenderer -d:ctInExtension \
    --out:"$component_ids_across_sessions_test" js src/frontend/tests/component_ids_across_sessions_test.nim
  node src/frontend/tests/jsdom-run.mjs "$component_ids_across_sessions_test"
  echo ""
  # A CI log tab and the `EditorVM` file it shows (`ui/ci_log_tabs`): closing
  # the tab closes the file, the shown tab's file is the active one, and a
  # shown source tab makes none active. Over jsdom for the same IsoNim
  # `core/nondet` reason as the suite above.
  echo "Running CI log tab wiring tests..."
  nim -d:nodejs -d:chronicles_enabled=off -d:ctRenderer -d:ctInExtension \
    --out:"$ci_log_tab_wiring_test" js src/frontend/tests/ci_log_tab_wiring_test.nim
  node src/frontend/tests/jsdom-run.mjs "$ci_log_tab_wiring_test"
  echo ""
  # *Stop* leaves Debug mode for Edit mode. `renderer.nim`'s `stopAction` was
  # `discard` from the initial open-source commit while `SHIFT+F5` dispatched
  # to it, and nothing could see that: no runnable lane can import
  # `renderer.nim` (`nim js` on it pulls the kdom/Monaco tree), so the two
  # renderer lanes compile-check it and an empty body compiles fine. The
  # behaviour therefore lives in the leaf `ui/stop_command.nim`, which this
  # runs.
  echo "Running Stop command tests..."
  nim -d:nodejs -d:chronicles_enabled=off -d:ctRenderer -d:ctInExtension \
    --out:"$stop_command_test" js src/frontend/tests/stop_command_test.nim
  node -e 'globalThis.window = globalThis; require(process.argv[1])' "$stop_command_test"
  echo ""
  # *Run to Cursor* is `ct/source-line-jump` with `behaviour = ForwardJump`,
  # and the enum crosses the wire as its ORDINAL. This is the Nim half of that
  # coupling; the Rust half is
  # `the_wire_form_of_jump_behaviour_is_the_nim_ordinal` in `dap_handler.rs`.
  echo "Running Run to Cursor wire tests..."
  nim -d:nodejs -d:chronicles_enabled=off -d:ctRenderer -d:ctInExtension \
    --out:"$run_to_cursor_test" js src/frontend/tests/run_to_cursor_test.nim
  node -e 'globalThis.window = globalThis; require(process.argv[1])' "$run_to_cursor_test"
  echo ""
  # A REQUEST THE BACKEND REFUSES MUST BECOME TEXT THE USER CAN READ, and it
  # must not read like a timeout. Asserted on the RENDERED TEXT of the real
  # status shell, driving the real `sendCtRequest` and
  # `resolvePendingDapResponse` over the frame `handle_message_browser`
  # builds.
  #
  # NOTE THE ABSENT `-d:ctInExtension`, which every other suite in this recipe
  # passes. The code under test is dap.nim's `when not defined(ctInExtension)`
  # arm: the continuation table that correlates a response to the request that
  # is waiting on it. Under `-d:ctInExtension` that table does not exist —
  # VS Code's debug client does the correlation — so compiling this with the
  # flag would silently test the wrong arm.
  #
  # The status shell reaches IsoNim's `core/nondet` too, so this runs over
  # jsdom for the same reason as the component ids suite above.
  echo "Running DAP refusal surfacing tests..."
  nim -d:nodejs -d:chronicles_enabled=off -d:ctRenderer \
    --out:"$dap_refusal_test" js src/frontend/tests/dap_refusal_surfaces_test.nim
  node src/frontend/tests/jsdom-run.mjs "$dap_refusal_test"
  echo ""
  echo "Running ACP notification tests..."
  just test-acp-notifications
  echo "Running IPC registry rebind tests..."
  nim -d:nodejs -d:chronicles_enabled=off -d:ctRenderer -d:ctInExtension \
    --out:"$ipc_registry_test" js src/frontend/tests/ipc_registry_test.nim
  node "$ipc_registry_test"
  echo ""
  echo "Running Nim language definition tests..."
  node src/frontend/tests/nimLanguage.test.mjs
  echo ""
  echo "Running Nim tokenizer pattern tests..."
  node src/frontend/tests/nimTokenizer.test.mjs
  echo ""
  echo "Running Nim Monarch grammar compilation tests..."
  node src/frontend/tests/nimMonarchDirect.test.mjs
  echo ""
  echo "Running Nim Monaco integration tests (real tokenizer)..."
  # `--no-warnings` and NOT `| grep -v ExperimentalWarning`: a pipeline's exit
  # status is the LAST command's, so the old form reported grep's rc and a
  # failing test could not fail this lane.  The flag drops the same line and
  # keeps node's rc, which `set -e` above then honours.
  node --no-warnings --experimental-loader ./src/frontend/tests/css-loader.mjs src/frontend/tests/nimMonacoTokenizer.test.mjs
  echo ""
  # Does trace content reach monaco-editor 0.54.0's bundled DOMPurify 3.1.7?
  # The file itself is the answer; this line is what keeps it answered.
  echo "Running Monaco markdown sanitizer reachability tests..."
  node --no-warnings --experimental-loader ./src/frontend/tests/css-loader.mjs src/frontend/tests/monacoMarkdownSanitizer.test.mjs
  echo ""
  # The renderer's three non-Monaco `innerHTML` sinks: a workspace path in the
  # file-conflict dialog, a context-menu label, and a recorded program's own
  # output through ansi_up.  The probe is compiled WITHOUT `-d:nodejs` on
  # purpose -- with it, `kdom` binds to an in-memory DOM emulation and
  # a test of what `innerHTML` does would be a test of the emulation.  Without
  # it the code reaches for browser globals, which the `.mjs` supplies from
  # jsdom, so the parser under test is a real one.
  echo "Running renderer HTML sink tests..."
  nim -d:chronicles_enabled=off -d:ctRenderer \
    --out:"$html_sinks_probe" js src/frontend/tests/html_sinks_probe.nim
  CT_HTML_SINKS_DONE="$html_sinks_done" node --no-warnings src/frontend/tests/htmlSinks.test.mjs "$html_sinks_probe"
  node --no-warnings src/frontend/tests/pagePolicy.test.mjs
  echo ""
  # Renderer modules RUN over jsdom (the `renderer-dom` lane): the web
  # renderer's `ct/load-locals` answers matched to the requests that produced
  # them, one request per stop, through the real response fan-out.
  echo "Running renderer-dom lane..."
  just test-renderer-dom
  echo ""
  # Browser-target suites RUN in a real page in headless Chromium (the
  # `renderer-chromium` lane): the view vocabulary's web binding in a real
  # document, with keys from Chromium's own input pipeline.
  echo "Running renderer-chromium lane..."
  just test-renderer-chromium
  echo ""
  echo "Running main-process lane..."
  just test-main-process

# Run the Playwright suite. Preserve argument boundaries, including grep values
# with spaces or quotes, through the Storybook guard and Playwright itself.
[positional-arguments]
test-e2e *args:
  #!/usr/bin/env bash
  set -e
  case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*|*_NT*|Darwin)
      # Windows and macOS: no DISPLAY needed.
      ;;
    *)
      if [ -z "${DISPLAY:-}" ]; then
        echo "Error: \$DISPLAY is not set. Electron tests require a display server." >&2
        echo "Use 'just test-gui' to run under Xvfb, or 'just test-gui-visible' from a desktop session." >&2
        exit 1
      fi
      ;;
  esac
  just ensure-storybook-static "$@"
  bash "${CODETRACER_REPO_ROOT_PATH}/ci/lib/npm-install.sh" "${CODETRACER_REPO_ROOT_PATH}/src/tests/gui"
  cd "${CODETRACER_REPO_ROOT_PATH}/src/tests/gui"
  # Playwright transpiles specs WITHOUT type-checking them, so a spec that
  # calls a helper with the wrong arguments, or a method its page object does
  # not have, loads and fails (or skips itself) at runtime instead of here.
  # `test-gui`, `test-gui-prebuilt` and the CI GUI job reach the suite through
  # this recipe, so the whole suite is type-checked once per run, whatever
  # subset of it the arguments select.
  npx tsc --noEmit
  CODETRACER_DEV_TOOLS=0 {{rq1}} npx playwright test --workers="${CODETRACER_TEST_WORKERS:-1}" "$@"

dev-tools-test-e2e *args:
  cd ${CODETRACER_REPO_ROOT_PATH}/src/tests/gui && \
    CODETRACER_DEV_TOOLS=1 {{rq1}} npx playwright test --workers="${CODETRACER_TEST_WORKERS:-1}" \
      {{args}}

# Show accumulated test timing statistics.
test-stats *args:
  cd "${CODETRACER_REPO_ROOT_PATH}/src/tests/gui" && \
    node scripts/analyze-stats.mjs {{args}}

# Delete all accumulated test stats.
test-stats-reset:
  rm -rf "${CODETRACER_REPO_ROOT_PATH}/src/tests/gui/test-stats"

# ====
# Python recorder tests

test-python-recorder:
  ./ci/test/python-recorder-smoke.sh

# Compile + run the `ct record` CLI dispatch tests under src/tests/cli/.
#
# These are NOT ViewModel tests, so `test-vm-native`'s
# `find src/tests/gui/tests` glob does not reach them — this recipe is their
# runner, and `src/ct_test/release_gate.nim`'s `CliRecordGateTests` is the
# registry that says they must exist and must not be skip-disabled.  Both are
# needed: a test named only in the gate array runs nowhere, and a test only
# reachable by a glob has nothing asserting it still exists.
#
# The three files split by what they need:
#   record_dispatch_test.nim          — pure table, no toolchain, always runs.
#   record_missing_recorder_test.nim  — drives the built `ct` with the
#                                       recorders removed from its
#                                       environment; needs `just build-once`.
#   record_dispatch_e2e_test.nim      — records real programs with the real
#                                       recorder siblings; skips a language
#                                       whose sibling is unusable, but has a
#                                       zero-test guard so an all-skipped run
#                                       fails rather than passing vacuously.
test-cli-record: vm-test-prereqs
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-cli-record.log) 2>&1
  # Discover the sibling recorders the e2e test records with, the same way
  # test-vm-recorder-gated does.  Everything after this — which files, which
  # flags, how a run is classified — is ci/lib/run-nim-test-lane.sh, so this
  # recipe cannot drift away from the other lanes' reporting the way six
  # hand-copied loops did.
  source scripts/detect-siblings.sh
  bash ci/lib/run-nim-test-lane.sh cli-record

# The `ct record` CLI suites that need the native backend (the
# `cli-record-native` lane; `ci/lib/test-lane-files.sh` says which and why):
# the `../codetracer-native-backend` checkout, `ct-native-replay` on PATH
# (`just ensure-ct-native-replay`, `just test-gui`, or `ci/setup-rr-backend.sh`
# in CI), rr, and `ct` and `db-backend-record` from `just build-once`. A
# missing one fails the suite by name; none of them skips.
#
# rr works only on some hosts, and the WASM ViewModel job that runs
# `test-cli-record` provisions none of these, so CI runs this in
# `test-ui-tests-rr` after its rr setup, `just test-gui` and `just build-once`.
test-cli-record-native: vm-test-prereqs
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-cli-record-native.log) 2>&1
  source scripts/detect-siblings.sh
  bash ci/lib/run-nim-test-lane.sh cli-record-native

# Run CLI record smoke tests for all supported languages.
# Exercises the full `ct record` code path (language detection → recorder
# dispatch → trace import) to catch PATH, format, and dispatch regressions.
# Pass language names to test a subset: just test-record-smoke ruby python
test-record-smoke *args:
  ./ci/test/cli-record-smoke.sh {{args}}

# ====
# Nim flow/omniscience integration tests
# Tests the db-backend's ability to resolve Nim global variables using mangled names
#
# Uses scripts/with-nim-* wrappers which can be chained with other language wrappers:
#   scripts/with-nim-1.6 scripts/with-rust-1.80 cargo nextest run ...

# Test with Nim 1.6.x (uses ROT13 mangling)
test-nim-flow-1_6:
  #!/usr/bin/env bash
  set -e
  echo "Testing Nim flow integration with Nim 1.6..."
  ./scripts/with-nim-1.6 nim --version
  cd src/db-backend
  ../../scripts/with-nim-1.6 cargo nextest run --no-capture test_nim_flow
  echo "Nim 1.6 flow test passed!"

# Test with Nim 2.0.x (uses direct mangling, no ROT13)
test-nim-flow-2_0:
  #!/usr/bin/env bash
  set -e
  echo "Testing Nim flow integration with Nim 2.0..."
  ./scripts/with-nim-2.0 nim --version
  cd src/db-backend
  ../../scripts/with-nim-2.0 cargo nextest run --no-capture test_nim_flow
  echo "Nim 2.0 flow test passed!"

# Test with Nim 2.2.x (uses direct mangling, no ROT13)
test-nim-flow-2_2:
  #!/usr/bin/env bash
  set -e
  echo "Testing Nim flow integration with Nim 2.2..."
  ./scripts/with-nim-2.2 nim --version
  cd src/db-backend
  ../../scripts/with-nim-2.2 cargo nextest run --no-capture test_nim_flow
  echo "Nim 2.2 flow test passed!"

# Test with all Nim versions
test-nim-flow-all:
  #!/usr/bin/env bash
  set -e
  echo "========================================"
  echo "Testing Nim flow with all Nim versions"
  echo "========================================"
  echo ""
  just test-nim-flow-1_6
  echo ""
  echo "----------------------------------------"
  echo ""
  just test-nim-flow-2_0
  echo ""
  echo "----------------------------------------"
  echo ""
  just test-nim-flow-2_2
  echo ""
  echo "========================================"
  echo "All Nim flow tests passed!"
  echo "========================================"

# ====
# Rust flow/omniscience integration tests
# Tests the db-backend's ability to load Rust local variables
#
# Note: db-backend requires Rust edition 2024 support, so older Rust versions
# won't work. Use scripts/with-rust-* wrappers which can be chained with other
# language wrappers for future multi-language testing.

# Test with current Rust (from environment)
test-rust-flow:
  #!/usr/bin/env bash
  set -e
  echo "Testing Rust flow integration..."
  rustc --version
  cd src/db-backend
  cargo nextest run --no-capture test_rust_flow
  echo "Rust flow test passed!"

# Test with Rust stable (via nix)
test-rust-flow-stable:
  #!/usr/bin/env bash
  set -e
  echo "Testing Rust flow integration with Rust stable..."
  ./scripts/with-rust-stable rustc --version
  cd src/db-backend
  ../../scripts/with-rust-stable cargo nextest run --no-capture test_rust_flow
  echo "Rust stable flow test passed!"

# Test with Rust nightly (via nix)
test-rust-flow-nightly:
  #!/usr/bin/env bash
  set -e
  echo "Testing Rust flow integration with Rust nightly..."
  ./scripts/with-rust-nightly rustc --version
  cd src/db-backend
  ../../scripts/with-rust-nightly cargo nextest run --no-capture test_rust_flow
  echo "Rust nightly flow test passed!"

# Rust flow tests — STABLE ONLY, despite the `-all` name.
#
# Unlike `test-nim-flow-all` above, which really does invoke all three of its
# per-version recipes, this invokes only `test-rust-flow-stable`.
# `test-rust-flow` (ambient toolchain) and `test-rust-flow-nightly` exist and
# are not run here; why they were left out is not recorded anywhere I could
# find, so do not read this as a statement that they are unsupported.
test-rust-flow-all:
  #!/usr/bin/env bash
  set -e
  echo "========================================"
  echo "Testing Rust flow with Rust stable only"
  echo "========================================"
  echo ""
  just test-rust-flow-stable
  echo ""
  echo "========================================"
  echo "Rust stable flow test passed!"
  echo "(test-rust-flow and test-rust-flow-nightly were NOT run)"
  echo "========================================"

# ====
# Python flow/omniscience integration test (DB-based, no rr required)
test-python-flow:
  #!/usr/bin/env bash
  set -e
  echo "Running Python flow integration test..."
  cd src/db-backend && cargo nextest run --no-capture test_python_flow
  echo "Python flow test passed!"

# Ruby flow/omniscience integration test (DB-based, no rr required)
test-ruby-flow:
  #!/usr/bin/env bash
  set -e
  echo "Running Ruby flow integration test..."
  cd src/db-backend && cargo nextest run --no-capture test_ruby_flow
  echo "Ruby flow test passed!"

# Value Origin Tracking per-language headless DAP tests on materialized
# traces (M3 of the Value Origin Tracking milestones).
#
# Each language's test file drives the real recorder against the M0
# fixture programs and asserts the per-hop chain shape against the
# per-fixture ANSWERS.md.
#
# The CT_TEST_LANGS environment variable filters which routed language test
# files are exercised. Accepts a comma-separated allowlist (case insensitive)
# of python/py, ruby/rb, and javascript/js/node. Unset or "all" runs those
# three suites. Explicitly empty values, empty tokens, unknown tokens and
# mixing "all" with another selector are errors.
#
# Examples:
#   CT_TEST_LANGS=python  just test-origin-dap
#   CT_TEST_LANGS=python,ruby just test-origin-dap
#   CT_TEST_LANGS=all just test-origin-dap   # same as unset
#
# Developer runs retain the suites' explicit optional-recorder skips. CI sets
# CT_ORIGIN_DAP_REQUIRED=1 for the Python-only per-PR gate; in that mode every
# Python prerequisite or query skip is a failure, and the gate proves that the
# exact seven named Python scenarios executed without a SKIPPED sentinel.
test-origin-dap:
  #!/usr/bin/env bash
  exec ./scripts/test-origin-dap.sh

# The recorder siblings `test-recorder-siblings` records with. Each must be
# checked out next to this repository (../<repo>).
recorder_siblings := "codetracer-cairo-recorder codetracer-circom-recorder codetracer-leo-recorder codetracer-cardano-recorder codetracer-solana-recorder codetracer-fuel-recorder codetracer-php-recorder codetracer-evm-recorder codetracer-flow-recorder codetracer-miden-recorder codetracer-move-recorder codetracer-polkavm-recorder codetracer-ton-recorder"

# Build the recorder siblings, each in its own dev shell with its own `just`
# targets (ci/test/build-recorder-siblings.sh), and check each artefact exists.
build-recorder-siblings:
  bash ci/test/build-recorder-siblings.sh {{recorder_siblings}}

# The db-backend tests that record through a sibling recorder this repo's dev
# shell does not ship: the Bash and Zsh flow tests, the PHP flow test, the
# value-origin tests for Aiken, Cairo, Circom, Leo, Solana and Sway, the Cairo
# GLI decode regression, and the flow / calltrace tests for Aiken, Cadence,
# Cairo, Circom, EVM / Solidity, Leo, MASM, Move, PolkaVM, Solana, Sway and
# Tolk. Run `just build-recorder-siblings` first (and
# `cargo build` in ../codetracer-shell-recorders for the shell recorders).
#
# Graceful skipping is OFF: every prerequisite is provisioned here, so a missing
# one fails. This is the `recorder-tests` job of cross-repo-tests.yml, and the
# lane ci/test/*-not-provided.*.txt names for these tests.
test-recorder-siblings:
  #!/usr/bin/env bash
  set -euo pipefail
  ws="$(cd .. && pwd)"
  export CODETRACER_ALLOW_GRACEFUL_TEST_SKIPPING=false
  export CODETRACER_BASH_RECORDER_PATH="$ws/codetracer-shell-recorders/bash-recorder/launcher.sh"
  export CODETRACER_ZSH_RECORDER_PATH="$ws/codetracer-shell-recorders/zsh-recorder/launcher.zsh"
  # The PHP extension is built against the PHP of the recorder's own shell and
  # loads only into that PHP, so that is the `php` the test runs.
  php="$(direnv exec "$ws/codetracer-php-recorder" bash -c 'command -v php')"
  export PATH="$(dirname "$php"):$PATH"
  cd src/db-backend
  cargo test --no-fail-fast \
    --test bash_flow_integration --test zsh_flow_integration \
    --test php_flow_dap_test \
    --test origin_aiken_dap_test --test origin_cairo_dap_test --test origin_circom_dap_test \
    --test origin_leo_dap_test --test origin_solana_dap_test --test origin_sway_dap_test \
    --test cairo_fixture_gli_decode \
    --test aiken_flow_dap_test --test cadence_flow_dap_test --test cairo_flow_dap_test \
    --test circom_flow_dap_test --test evm_load_calltrace_test --test leo_flow_dap_test \
    --test leo_search_calltrace_test --test masm_flow_dap_test --test move_flow_dap_test \
    --test polkavm_flow_dap_test --test solana_flow_dap_test --test solidity_flow_dap_test \
    --test solidity_flow_integration --test sway_flow_dap_test --test tolk_flow_dap_test \
    -- --nocapture

# CodeTracer's PHP consumers against a FRESH recording made with the
# ../codetracer-php-recorder checkout: builds its extension in its own dev
# shell, records one `php -S` request session with it, then runs the
# db-backend's php_flow_dap_test (which records its own PHP program) and the
# Request Panel ViewModel suite php_request_panel_vm_test.nim on that session
# (CODETRACER_PHP_REQUEST_PANEL_FIXTURE; the checked-in fixture is untouched).
# Ends with a `TEST-COUNTS:` line and fails on any failed or skipped test, or
# none. This is the body of the PHP recorder's downstream lane
# (.github/workflows/php-recorder-downstream.yml). See
# ci/test/php-recorder-consumers.sh.
test-php-recorder-consumers:
  bash ci/test/php-recorder-consumers.sh

# CodeTracer's consumers of the ../codetracer-image-diff checkout: the PLAT-37
# parity suite through its C ABI shim and real FLIP, a `nim c` and a `nim cpp`
# compile of every module that imports image_diff, and the flake's
# codetracer-image-diff input locked to that checkout. Ends with a
# `TEST-COUNTS:` line and fails on any failed or skipped test, or none. Pass
# `--expect-image-diff-rev <sha>` to pin the checkout, `--list` for the
# selection. The body of the library's downstream lane
# (.github/workflows/image-diff-downstream.yml); run it inside the `ci` dev
# shell. See ci/test/image-diff-consumers.sh.
test-image-diff-consumers *args:
  bash ci/test/image-diff-consumers.sh {{args}}

# The WebAssembly boundary-recording checks: record each demo from this
# tree and replay it.
#
# These three fixtures — the imported-memory calldata demo (spec §3.3/§3.4),
# the NaN-payload demo, and the four-module parity corpus — each
# ship a `verify.sh` that was reachable only by knowing it existed. Nothing
# ran them, which is how one of them came to pass vacuously: its negative
# control edited the host state in the `boundary_state.json` sidecar only,
# and once the recorder started carrying the same state in the event stream
# too the replayer began refusing the edited recording outright instead of
# diverging. The control kept printing `ok` about a code path it had
# stopped reaching. A committed recording is what let that sit — it
# predated the in-stream carrier, so the edit still produced the old shape.
#
# Each script now records from the current tree (~40 s per fixture, cached
# by `scripts/materialize-recording.sh` and re-recorded when any recorder
# binary changes) and fails loudly rather than skipping.
#
# Needs the wazero replayer built (`just build` in codetracer-wasm-recorder).
verify-wasm-recordings:
  bash ci/test/wasm-recordings.sh

# M29 cross-process value-origin envelope, per
# `GUI/Test-Scenarios/Cross-Process-Origin-E2E-Test-Design.md` §6 — the
# canonical entrypoint consumed by CI for the cross-process matrix.
#
# Runs the 2-trace DAP suite (Fixture A — Python aiohttp + JS frontend,
# Modes 1 / 3 + parity + terminator regressions), the 3-trace JS ↔ WASM ↔
# backend chain landed under TCT-M3 / TCT-M5 batches 4-5-6
# (`account-balance-with-wasm/` fixture), the 3-trace `ct/listProcesses`
# event regression, and the gated Playwright specs
# `cross-tracer-three-recording.spec.ts` +
# `event-log-correlation-markers-three-trace.spec.ts` when present.
#
# The three recordings are PRODUCED by the gate from the tree under test
# (`scripts/materialize-recording.sh`), not committed: a container written by
# today's recorder and replayed by today's replayer keeps passing after the
# recorder changes underneath it, which is the failure this suite exists to
# catch. The required gate fails closed when the pipeline cannot run, when a
# produced payload is incomplete, or when either Playwright spec, the built
# frontend or a display provider is absent. It validates exact Rust and
# Playwright manifests/counts and rejects every skip sentinel; missing coverage
# can never produce a successful CI result.
test-cross-process:
  #!/usr/bin/env bash
  exec ./scripts/test-cross-process.sh

# M29 — one-command demo launcher for the three-trace
# `account-balance-with-wasm` cross-tracer fixture.
#
# This recipe records the demo (through `scripts/materialize-recording.sh`,
# which is honestly gated on the wasm32 rustup target + ct-instrument +
# codetracer-js-recorder + session-manager + Playwright, and caches the
# result keyed on all of them) and then hands the `session.toml` manifest
# to `ct replay -t` so the GUI opens the three-trace session for manual
# chain-walking. Same production as the `test-cross-process` envelope,
# without the cargo / Playwright stages — the goal here is interactive
# inspection, not regression coverage.
#
# Doc page: docs/book/src/usage_guide/cross-tracer-demo.md.
demo-cross-tracer:
  #!/usr/bin/env bash
  set -euo pipefail
  echo "=== M29 cross-tracer demo — account-balance-with-wasm ==="

  # The recordings are produced, not committed. `materialize-recording.sh`
  # runs the five-stage pipeline the first time and serves its cache
  # afterwards, and re-runs it whenever the demo's sources or any of the
  # recorder binaries change — so what the GUI opens is always a recording
  # of the tree you are standing in.
  # The materialiser refuses without ct-instrument, session-manager and a
  # built codetracer-js-recorder; build them first (the same provisioning
  # `just test-cross-process` uses), failing by name when a sibling is absent.
  echo "[demo] Building the recording tools (ct-instrument, session-manager, codetracer-js-recorder)"
  CODETRACER_RECORD_WEB_BIN="$(bash scripts/provision-cross-process-recording.sh)"
  export CODETRACER_RECORD_WEB_BIN
  echo "[demo] Recording the three-tier demo from this tree (cached after the first run)"
  recordings="$(./scripts/materialize-recording.sh cross-process-three-trace)"
  session="$recordings/session.toml"
  [ -f "$session" ] || { echo "ERROR: no session manifest at $session" >&2; exit 1; }

  echo "[demo] Launching CodeTracer GUI with session manifest: $session"
  exec ct replay -t "$session"

# RS-M4 — one-command "watch HTTP requests arrive in CodeTracer".
#
# ############################################################################
# # THE SPANS ARE SYNTHESISED.  THE PANEL PATH IS REAL.                      #
# ############################################################################
#
# No language recorder emits `span_type: "web-request"` records yet — per
# language emission is RS-M5..RS-M9 (Python, Ruby, PHP, Elixir, JS), every one
# of which depends on RS-M4.  So this recipe cannot record a real server; it
# produces the container with the CANONICAL Nim writer instead
# (`codetracer-trace-format-nim`'s multi_stream_writer + span_stream, the same
# writer the recorders link and the same path
# `src/db-backend/tests/fixtures/span_stream/gen_span_fixtures.nim` uses).
#
# EVERYTHING DOWNSTREAM OF THE CONTAINER IS PRODUCTION CODE: `ct replay` opens
# it, the db-backend's Rust span reader decodes spans.dat/spans.idx, meta.dat
# bit 13 gates it, `ct/load-request-spans-since` tails it, and the Request
# Panel's ViewModel merges the deltas and renders the rows.
#
# RS-M5+ replaces the synthetic producer with a real server under its
# language's recorder and adds `just demo-request-panel <that lang>`.  Nothing
# else in this recipe changes: only who writes the span records.
#
# LANG selects the producer:
#
#   synthetic — the RS-M4 producer described above (no server, real container).
#   python    — RS-M5: a REAL Flask app served over real HTTP by a real recorded
#               process, whose middleware writes the span records itself.  The
#               container production lives in the sibling
#               `codetracer-python-recorder` repo (only it can record Python);
#               this recipe delegates to its
#               `just demo-request-panel-python` and then opens the result.
#   ruby      — RS-M6: the same, with a REAL Sinatra app and the Rack
#               middleware, produced by the sibling `codetracer-ruby-recorder`
#               repo's `just demo-request-panel-ruby`.
#   php       — RS-M7: a REAL `php -S` worker, one continuous recording whose
#               timeline is partitioned by the requests it served.
#   elixir    — RS-M8: a REAL Cowboy listener serving a real `Plug.Router`,
#               where each request is its own BEAM process and so its own
#               container thread.
#   js        — RS-M9: a REAL Express app on a real `http.Server`, where every
#               request is a slice of ONE event loop.  CODETRACER_DEMO_SCHEDULE
#               picks `sequential` (the default) or `concurrent`, which
#               interleaves the handlers so their step ranges overlap.
#   native    — RS-M10: a REAL nginx recorded by `ct-mcr`, where NOTHING in the
#               recorded program knows what a request is.  There is no
#               middleware seam in nginx and the recorder records syscalls, so
#               the spans are DISCOVERED afterwards from the recording's own
#               `recv` / `writev` payloads and appended to the container.
#
# Each language milestone adds its own value the same way.  See the "Trying it" section of
# codetracer-specs/GUI/Core-Panes/Request-Panel.md.
demo-request-panel LANG="synthetic":
  #!/usr/bin/env bash
  set -euo pipefail
  echo "=== Request Panel demo — {{LANG}} ==="

  if [ "{{LANG}}" = "python" ]; then
    # RS-M5.  The recorder sibling records the demo app into $CODETRACER_DEMO_DIR
    # and prints the spans it wrote; the GUI half stays here so every language
    # opens the session exactly the same way.
    demo_dir="${CODETRACER_DEMO_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/codetracer/demos/request-panel-python}"
    recorder_repo="${CODETRACER_PYTHON_RECORDER_DIR:-$(pwd)/../codetracer-python-recorder}"
    if [ ! -f "$recorder_repo/Justfile" ]; then
      {
        echo "ERROR: no codetracer-python-recorder checkout at $recorder_repo."
        echo "The Python demo records a real Flask app with that recorder, so the"
        echo "sibling repo has to be present (override with"
        echo "CODETRACER_PYTHON_RECORDER_DIR=/path/to/codetracer-python-recorder)."
      } >&2
      exit 1
    fi
    echo "[demo] recording the Flask demo app with the Python recorder"
    # Its own dev shell: the recorder needs its Rust/maturin toolchain and its
    # uv environment, neither of which is in codetracer's shell.
    # CODETRACER_DEMO_RECORD_ONLY keeps the sibling recipe from opening its own
    # GUI: `ct` is on PATH inside this shell, and two replays of one session is
    # not what the demo promises.
    (
      cd "$recorder_repo"
      CODETRACER_DEMO_DIR="$demo_dir" CODETRACER_DEMO_RECORD_ONLY=1 \
        repro exec . -- just demo-request-panel-python flask
    )
    # `ct print -f http` reads spans.dat through the Nim reader, so a failure to
    # render in the GUI stays distinguishable from a failure to record.
    ct print -f http "$demo_dir" || true
    echo "[demo] launching the GUI; the REQUESTS panel docks itself once the"
    echo "[demo] first delta arrives (bottom edge strip if you close it)."
    exec ct replay -t "$demo_dir"
  fi

  if [ "{{LANG}}" = "ruby" ]; then
    # RS-M6.  Same shape as the Python arm above: the recorder sibling records
    # the demo app into $CODETRACER_DEMO_DIR and prints the spans it wrote; the
    # GUI half stays here so every language opens the session the same way.
    demo_dir="${CODETRACER_DEMO_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/codetracer/demos/request-panel-ruby}"
    recorder_repo="${CODETRACER_RUBY_RECORDER_DIR:-$(pwd)/../codetracer-ruby-recorder}"
    if [ ! -f "$recorder_repo/Justfile" ]; then
      {
        echo "ERROR: no codetracer-ruby-recorder checkout at $recorder_repo."
        echo "The Ruby demo records a real Sinatra app with that recorder, so the"
        echo "sibling repo has to be present (override with"
        echo "CODETRACER_RUBY_RECORDER_DIR=/path/to/codetracer-ruby-recorder)."
      } >&2
      exit 1
    fi
    echo "[demo] recording the Sinatra demo app with the Ruby recorder"
    # Its own dev shell: the recorder needs its Rust toolchain and a Ruby with
    # Sinatra and Rails, none of which is in codetracer's shell.
    # CODETRACER_DEMO_RECORD_ONLY keeps the sibling recipe from opening its own
    # GUI: `ct` is on PATH inside this shell, and two replays of one session is
    # not what the demo promises.
    (
      cd "$recorder_repo"
      CODETRACER_DEMO_DIR="$demo_dir" CODETRACER_DEMO_RECORD_ONLY=1 \
        repro exec . -- just demo-request-panel-ruby sinatra
    )
    # `ct print -f http` reads spans.dat through the Nim reader, so a failure to
    # render in the GUI stays distinguishable from a failure to record.
    ct print -f http "$demo_dir" || true
    echo "[demo] launching the GUI; the REQUESTS panel docks itself once the"
    echo "[demo] first delta arrives (bottom edge strip if you close it)."
    exec ct replay -t "$demo_dir"
  fi

  if [ "{{LANG}}" = "php" ]; then
    # RS-M7.  Same shape as the Python and Ruby arms: the recorder sibling
    # records the demo app into $CODETRACER_DEMO_DIR and prints the spans it
    # wrote; the GUI half stays here so every language opens the session the
    # same way.
    demo_dir="${CODETRACER_DEMO_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/codetracer/demos/request-panel-php}"
    recorder_repo="${CODETRACER_PHP_RECORDER_DIR:-$(pwd)/../codetracer-php-recorder}"
    if [ ! -f "$recorder_repo/Justfile" ]; then
      {
        echo "ERROR: no codetracer-php-recorder checkout at $recorder_repo."
        echo "The PHP demo records a real \`php -S\` server with that recorder, so"
        echo "the sibling repo has to be present (override with"
        echo "CODETRACER_PHP_RECORDER_DIR=/path/to/codetracer-php-recorder)."
      } >&2
      exit 1
    fi
    echo "[demo] recording the PHP demo app with the PHP recorder"
    # Its own dev shell: the recorder needs php with development headers and
    # phpize to build its C extension, neither of which is in codetracer's shell.
    # CODETRACER_DEMO_RECORD_ONLY keeps the sibling recipe from opening its own
    # GUI: `ct` is on PATH inside this shell, and two replays of one session is
    # not what the demo promises.
    (
      cd "$recorder_repo"
      CODETRACER_DEMO_DIR="$demo_dir" CODETRACER_DEMO_RECORD_ONLY=1 \
        repro exec . -- just demo-request-panel-php builtin
    )
    # A PHP worker owns its recording, so the container lives under
    # $demo_dir/worker_<pid>/; the recipe leaves the path it used in a marker
    # file rather than making this side guess the worker's pid.
    worker_dir="$(cat "$demo_dir/.worker_dir")"
    # `ct print -f http` reads spans.dat through the Nim reader, so a failure to
    # render in the GUI stays distinguishable from a failure to record.
    ct print -f http "$worker_dir" || true
    echo "[demo] launching the GUI; the REQUESTS panel docks itself once the"
    echo "[demo] first delta arrives (bottom edge strip if you close it)."
    exec ct replay -t "$worker_dir"
  fi

  if [ "{{LANG}}" = "elixir" ]; then
    # RS-M8.  Same shape as the Python, Ruby and PHP arms: the recorder sibling
    # records the demo app into $CODETRACER_DEMO_DIR and prints the spans it
    # wrote; the GUI half stays here so every language opens the session the
    # same way.
    demo_dir="${CODETRACER_DEMO_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/codetracer/demos/request-panel-elixir}"
    recorder_repo="${CODETRACER_BEAM_RECORDER_DIR:-$(pwd)/../codetracer-beam-recorder}"
    framework="${CODETRACER_DEMO_FRAMEWORK:-plug}"
    if [ ! -f "$recorder_repo/Justfile" ]; then
      {
        echo "ERROR: no codetracer-beam-recorder checkout at $recorder_repo."
        echo "The Elixir demo records a real Cowboy listener with that recorder,"
        echo "so the sibling repo has to be present (override with"
        echo "CODETRACER_BEAM_RECORDER_DIR=/path/to/codetracer-beam-recorder)."
      } >&2
      exit 1
    fi
    echo "[demo] recording the Elixir demo app with the BEAM recorder ($framework)"
    # Its own dev shell: the recorder needs erlang, elixir, rebar3 and a cargo
    # toolchain, none of which are in codetracer's shell.
    # CODETRACER_DEMO_RECORD_ONLY keeps the sibling recipe from opening its own
    # GUI: `ct` is on PATH inside this shell, and two replays of one session is
    # not what the demo promises.
    (
      cd "$recorder_repo"
      CODETRACER_DEMO_DIR="$demo_dir" CODETRACER_DEMO_RECORD_ONLY=1 \
        repro exec . -- just demo-request-panel-elixir "$framework"
    )
    # `ct print -f http` reads spans.dat through the Nim reader, so a failure to
    # render in the GUI stays distinguishable from a failure to record.
    ct print -f http "$demo_dir" || true
    echo "[demo] launching the GUI; the REQUESTS panel docks itself once the"
    echo "[demo] first delta arrives (bottom edge strip if you close it)."
    exec ct replay -t "$demo_dir"
  fi

  if [ "{{LANG}}" = "js" ]; then
    # RS-M9.  Same shape as the Python, Ruby, PHP and Elixir arms: the recorder
    # sibling records the demo app into $CODETRACER_DEMO_DIR and prints the
    # spans it wrote; the GUI half stays here so every language opens the
    # session the same way.
    demo_dir="${CODETRACER_DEMO_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/codetracer/demos/request-panel-js}"
    recorder_repo="${CODETRACER_JS_RECORDER_DIR:-$(pwd)/../codetracer-js-recorder}"
    schedule="${CODETRACER_DEMO_SCHEDULE:-sequential}"
    if [ ! -f "$recorder_repo/Justfile" ]; then
      {
        echo "ERROR: no codetracer-js-recorder checkout at $recorder_repo."
        echo "The JS demo records a real Express server with that recorder, so"
        echo "the sibling repo has to be present (override with"
        echo "CODETRACER_JS_RECORDER_DIR=/path/to/codetracer-js-recorder)."
      } >&2
      exit 1
    fi
    echo "[demo] recording the Express demo app with the JS recorder ($schedule)"
    # Its own dev shell: the recorder needs node, npm and a cargo toolchain to
    # build its napi-rs addon, none of which is in codetracer's shell.
    # CODETRACER_DEMO_RECORD_ONLY keeps the sibling recipe from opening its own
    # GUI: `ct` is on PATH inside this shell, and two replays of one session is
    # not what the demo promises.
    (
      cd "$recorder_repo"
      CODETRACER_DEMO_DIR="$demo_dir" CODETRACER_DEMO_RECORD_ONLY=1 \
        repro exec . -- just demo-request-panel-js "$schedule"
    )
    # The recorder writes `<out>/trace-<n>/`; the recipe leaves the path it
    # used in a marker file rather than making this side guess the handle.
    trace_dir="$(cat "$demo_dir/.trace_dir")"
    # `ct print -f http` reads spans.dat through the Nim reader, so a failure to
    # render in the GUI stays distinguishable from a failure to record.
    ct print -f http "$trace_dir" || true
    echo "[demo] launching the GUI; the REQUESTS panel docks itself once the"
    echo "[demo] first delta arrives (bottom edge strip if you close it)."
    exec ct replay -t "$trace_dir"
  fi

  if [ "{{LANG}}" = "native" ]; then
    # RS-M10.  Same shape as the arms above, with one difference that is the
    # whole point of the milestone: the recorder sibling does not instrument
    # the server at all.  It records a real nginx with `ct-mcr`, then reads
    # that container's own OS events back and writes the request spans it
    # discovers into the same container.
    demo_dir="${CODETRACER_DEMO_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/codetracer/demos/request-panel-native}"
    recorder_repo="${CODETRACER_NATIVE_RECORDER_DIR:-$(pwd)/../codetracer-native-recorder}"
    if [ ! -f "$recorder_repo/Justfile" ]; then
      {
        echo "ERROR: no codetracer-native-recorder checkout at $recorder_repo."
        echo "The native demo records a real nginx with ct-mcr, so the sibling"
        echo "repo has to be present (override with"
        echo "CODETRACER_NATIVE_RECORDER_DIR=/path/to/codetracer-native-recorder)."
      } >&2
      exit 1
    fi
    echo "[demo] recording nginx with ct-mcr"
    # Its own dev shell: the recorder needs its Nim/Rust toolchain and ships
    # the nginx the recording runs, neither of which is in codetracer's shell.
    (
      cd "$recorder_repo"
      CODETRACER_DEMO_DIR="$demo_dir" repro exec . -- just demo-request-panel-native
    )
    # ct-mcr writes ONE container per recording; the recipe leaves the path it
    # used in a marker file rather than making this side guess the name.
    trace_file="$(cat "$demo_dir/.trace_file")"
    # `ct print -f http` reads spans.dat through the Nim reader, so a failure to
    # render in the GUI stays distinguishable from a failure to record.
    ct print -f http "$trace_file" || true
    echo "[demo] launching the GUI; the REQUESTS panel docks itself once the"
    echo "[demo] first delta arrives (bottom edge strip if you close it)."
    # `-t` names the trace DIRECTORY, which `importTrace` then searches for the
    # `.ct` container — the same thing every other arm above passes.  Handing it
    # the container file instead fails in `importTrace` with "no `.ct` CTFS
    # container found in <file>" before the GUI is ever reached.  `ct print`
    # above is the one that takes the container path itself.
    exec ct replay -t "$demo_dir"
  fi

  if [ "{{LANG}}" != "synthetic" ]; then
    {
      echo "ERROR: no recorder emits web-request spans for '{{LANG}}' yet."
      echo
      echo "Today:  just demo-request-panel synthetic"
      echo "        just demo-request-panel python"
      echo "        just demo-request-panel ruby"
      echo "        just demo-request-panel php"
      echo "        just demo-request-panel elixir      # CODETRACER_DEMO_FRAMEWORK=plug|phoenix"
      echo "        just demo-request-panel js          # CODETRACER_DEMO_SCHEDULE=sequential|concurrent"
      echo "        just demo-request-panel native      # nginx under ct-mcr; spans are DISCOVERED"
    } >&2
    exit 1
  fi

  demo_dir="${CODETRACER_DEMO_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/codetracer/demos/request-panel}"
  work="${TMPDIR:-/tmp}/ct-demo-request-panel"
  mkdir -p "$work"

  if ! command -v nim >/dev/null 2>&1; then
    {
      echo "ERROR: no 'nim' on PATH.  The demo container is written by the"
      echo "canonical Nim writer, so this recipe needs the dev shell:"
      echo "  repro exec . -- just demo-request-panel {{LANG}}"
    } >&2
    exit 1
  fi

  echo "[demo] compiling the container producer (canonical Nim writer)"
  nim c -d:release --hints:off --warnings:off \
    --out:"$work/demo_request_session" \
    src/tools/demo_request_session.nim

  echo "[demo] producing the demo container in $demo_dir"
  rm -rf "$demo_dir"
  container=$("$work/demo_request_session" "$demo_dir")
  echo "[demo] wrote $container"

  # Show what the panel is about to display, straight out of the container,
  # so a failure to render in the GUI is distinguishable from a failure to
  # record.  `ct print -f http` reads spans.dat through the Nim reader.
  ct print -f http "$demo_dir" || true

  echo "[demo] launching the GUI; the REQUESTS panel docks itself once the"
  echo "[demo] first delta arrives (bottom edge strip if you close it)."
  exec ct replay -t "$demo_dir"

# RS-M4 — the same demo, but the container GROWS while the GUI watches it, so
# rows appear live and one request is seen in flight before it settles.
#
# The in-flight row is a real observation, not a figure of speech.  One stage
# (`--through=6 --open-only`) stops INSIDE request 6: its open span record is
# published, its completion is not.  That stage has to exist as its own step,
# because a stage that published the open record and its completion together
# would be one atomic rename, and the backend applies `resolve_spans` WITHIN a
# delta — the panel would only ever see the settled row.  With the extra step
# the panel shows request 6 greyed and status-less for one interval, then
# settles it.
#
# Read the header of `demo-request-panel` first: the spans are synthesised the
# same way here.  One extra caveat is specific to this recipe:
# `MultiStreamTraceWriter` builds its container IN MEMORY and serialises at
# close (see `flushSpans`' own docs in
# codetracer-trace-format-nim/src/codetracer_trace_writer/multi_stream_writer.nim),
# so the grower rewrites the whole image and renames it into place rather than
# appending to a live file.  Every stage nonetheless re-seals its earlier chunks
# to the SAME bytes — seal points and record contents are both derived from the
# request index, never from the stage count — so each stage's span stream is a
# strict CHUNK PREFIX of the next. Replay explicitly follows requests with
# --follow-request-spans=1: each poll asks for the count and refreshes the
# bounded visible window, including the in-flight row's later completion.
# Following continues until the window closes; a finalized stage does not
# advertise whether another stage will replace it.
#
# The staged containers are asserted headlessly by
# src/tests/gui/tests/request-panel/demo_recipe_vm_test.nim, over the same stage
# sequence the loop below walks.
demo-request-panel-live LANG="synthetic" INTERVAL="2":
  #!/usr/bin/env bash
  set -euo pipefail
  echo "=== RS-M4 Request Panel demo (live session) — {{LANG}} ==="

  if [ "{{LANG}}" != "synthetic" ]; then
    echo "ERROR: only 'synthetic' exists today; see just demo-request-panel." >&2
    exit 1
  fi

  demo_dir="${CODETRACER_DEMO_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/codetracer/demos/request-panel-live}"
  work="${TMPDIR:-/tmp}/ct-demo-request-panel"
  mkdir -p "$work"

  if ! command -v nim >/dev/null 2>&1; then
    echo "ERROR: no 'nim' on PATH; run under 'direnv exec .'." >&2
    exit 1
  fi

  echo "[demo] compiling the container producer"
  nim c -d:release --hints:off --warnings:off \
    --out:"$work/demo_request_session" \
    src/tools/demo_request_session.nim

  echo "[demo] seeding the session with its first request"
  rm -rf "$demo_dir"
  "$work/demo_request_session" "$demo_dir" --through=1 >/dev/null

  # Grow the session in the background while the GUI tails it.  The GUI polls
  # the count and visible request window every 500 ms, so a 2 s stage interval makes
  # each new row visibly arrive on its own.
  #
  # The `--open-only` element is the in-flight step: it adds request 6's open
  # record and nothing else, so the panel renders it as in flight until the next
  # stage — one interval later — appends the completion.
  stages=(
    "--through=2"
    "--through=3"
    "--through=4"
    "--through=5"
    "--through=6 --open-only"
    "--through=6"
    "--through=7"
    "--through=8"
  )
  (
    for stage in "${stages[@]}"; do
      sleep "{{INTERVAL}}"
      # Unquoted on purpose: an element may carry two flags.
      "$work/demo_request_session" "$demo_dir" $stage >/dev/null
      echo "[demo] session grew: $stage"
    done
    echo "[demo] session complete (8 requests)"
  ) &

  # `ct replay` execv()s into Electron on POSIX, so this shell is replaced and
  # never reaches a `wait`.  The grower is already a detached child and keeps
  # feeding the container; it exits on its own after the eighth stage.
  echo "[demo] launching the GUI — watch rows appear in the REQUESTS panel"
  exec ct replay --follow-request-spans=1 -t "$demo_dir"

# Elixir materialized trace DAP flow integration test (DB-based, no rr required).
# Uses CODETRACER_BEAM_RECORDER_PATH for explicit sibling discovery
# (legacy CODETRACER_ELIXIR_RECORDER_PATH still honored during the BEAM rename
# migration window).
test-elixir-flow:
  #!/usr/bin/env bash
  set -euo pipefail
  echo "Running Elixir materialized trace DAP flow integration test..."
  ./ci/test/beam-flow-cross-repo.sh e2e_cross_repo_ci_elixir_flow
  echo "Elixir flow test passed!"

# Erlang materialized trace DAP flow integration test (DB-based, no rr required).
# Uses the same codetracer-beam-recorder binary as the Elixir test.
test-erlang-flow:
  #!/usr/bin/env bash
  set -euo pipefail
  echo "Running Erlang materialized trace DAP flow integration test..."
  ./ci/test/beam-flow-cross-repo.sh e2e_cross_repo_ci_erlang_flow
  echo "Erlang flow test passed!"

# Combined BEAM (Elixir + Erlang) DAP flow integration test umbrella.
# Runs both language flows against the canonical fixtures from the
# codetracer-beam-recorder sibling and asserts the zero-test guard.
test-beam-flow:
  #!/usr/bin/env bash
  set -euo pipefail
  echo "Running BEAM materialized trace DAP flow integration tests..."
  ./ci/test/beam-flow-cross-repo.sh e2e_cross_repo_ci_beam_flow
  ./ci/test/beam-flow-cross-repo.sh verify_beam_flow_zero_test_guard
  echo "BEAM flow tests passed!"

# Noir flow/omniscience integration test (DB-based, no rr required)
test-noir-flow:
  #!/usr/bin/env bash
  set -e
  echo "Running Noir flow integration test..."
  cd src/db-backend && cargo nextest run --no-capture --run-ignored all test_noir_flow
  echo "Noir flow test passed!"

# WASM client-side replay test — verifies the browser-only replay path.
# The WASM pkg must be pre-built (run `cd src/db-backend && bash build_wasm.sh`).
# Uses Playwright to drive a real browser that fetches trace files from a dumb
# HTTP server and runs the DAP protocol entirely in a WebWorker via WASM.
test-wasm-replay *args:
  #!/usr/bin/env bash
  set -e
  WASM_PKG="src/db-backend/wasm-testing/pkg/db_backend.js"
  if [ ! -f "$WASM_PKG" ]; then
    echo "WASM package not found. Building..."
    cd src/db-backend && bash build_wasm.sh
    cd ../..
  fi
  echo "Running WASM client-side replay tests..."
  bash ci/lib/npm-install.sh src/tests/gui
  cd src/tests/gui && \
    npx playwright test tests/wasm-replay/ {{args}}

# WASM flow/omniscience integration test (DB-based, no rr required)
# Requires: wazero on PATH, wasm32-wasip1 Rust target installed
test-wasm-flow:
  #!/usr/bin/env bash
  set -e
  echo "Running WASM flow integration test..."
  cd src/db-backend && cargo nextest run --no-capture test_wasm_flow
  echo "WASM flow test passed!"

# Stylus flow/omniscience integration test (requires Arbitrum devnode)
# Prerequisites: devnode at localhost:8547, cargo-stylus, cast (Foundry), wazero
test-stylus-flow:
  #!/usr/bin/env bash
  set -e
  echo "Running Stylus flow integration test..."
  echo "NOTE: Requires Arbitrum devnode running at localhost:8547"
  cd src/db-backend && cargo nextest run --no-capture --run-ignored all test_stylus_flow_integration
  echo "Stylus flow test passed!"

# Solidity/EVM flow/omniscience integration test (DB-based, no rr required)
# Prerequisites: codetracer-evm-recorder binary, solc (Solidity compiler), anvil (Foundry)
# Set CODETRACER_EVM_RECORDER_PATH to override the binary path.
test-solidity-flow:
  #!/usr/bin/env bash
  set -e
  echo "Running Solidity/EVM flow integration test..."

  # Build the evm-recorder if the binary doesn't exist
  EVM_RECORDER="${CODETRACER_EVM_RECORDER_PATH:-../codetracer-evm-recorder/target/debug/codetracer-evm-recorder}"
  if [ ! -f "$EVM_RECORDER" ]; then
    echo "Building codetracer-evm-recorder..."
    repro exec ../codetracer-evm-recorder -- cargo build
  fi
  export CODETRACER_EVM_RECORDER_PATH="$(realpath "$EVM_RECORDER")"

  # Use the evm-recorder's dev shell for solc/anvil
  repro exec ../codetracer-evm-recorder -- \
    bash -c 'cd "$1" && shift && exec "$@"' solidity-flow "$PWD" cargo nextest run --no-capture --run-ignored all \
      --manifest-path src/db-backend/Cargo.toml \
      test_solidity_flow solidity_flow_dap
  echo "Solidity flow test passed!"

# Miden/MASM flow/omniscience integration test (DB-based, no rr required)
# Prerequisites: codetracer-miden-recorder binary
# Set CODETRACER_MIDEN_RECORDER_PATH to override the binary path.
test-masm-flow:
  #!/usr/bin/env bash
  set -e
  echo "Running Miden/MASM flow integration test..."
  MIDEN_RECORDER="${CODETRACER_MIDEN_RECORDER_PATH:-../codetracer-miden-recorder/target/debug/codetracer-miden-recorder}"
  if [ -f "$MIDEN_RECORDER" ]; then
    export CODETRACER_MIDEN_RECORDER_PATH="$(realpath "$MIDEN_RECORDER")"
  fi
  cd src/db-backend && cargo nextest run --no-capture --run-ignored all masm_flow_dap
  echo "MASM flow test passed!"

# Sway/FuelVM flow/omniscience integration test (DB-based, no rr required)
# Prerequisites: codetracer-fuel-recorder binary, forc (Fuel compiler)
# Set CODETRACER_FUEL_RECORDER_PATH to override the binary path.
test-sway-flow:
  #!/usr/bin/env bash
  set -e
  echo "Running Sway/FuelVM flow integration test..."
  FUEL_RECORDER="${CODETRACER_FUEL_RECORDER_PATH:-../codetracer-fuel-recorder/target/debug/codetracer-fuel-recorder}"
  if [ -f "$FUEL_RECORDER" ]; then
    export CODETRACER_FUEL_RECORDER_PATH="$(realpath "$FUEL_RECORDER")"
  fi
  cd src/db-backend && cargo nextest run --no-capture --run-ignored all sway_flow_dap
  echo "Sway flow test passed!"

# Move/Sui flow/omniscience integration test (DB-based, no rr required)
# Prerequisites: codetracer-move-recorder binary
# Set CODETRACER_MOVE_RECORDER_PATH to override the binary path.
test-move-flow:
  #!/usr/bin/env bash
  set -e
  echo "Running Move/Sui flow integration test..."
  MOVE_RECORDER="${CODETRACER_MOVE_RECORDER_PATH:-../codetracer-move-recorder/target/debug/codetracer-move-recorder}"
  if [ -f "$MOVE_RECORDER" ]; then
    export CODETRACER_MOVE_RECORDER_PATH="$(realpath "$MOVE_RECORDER")"
  fi
  cd src/db-backend && cargo nextest run --no-capture --run-ignored all move_flow_dap
  echo "Move flow test passed!"

# Solana/SBF flow/omniscience integration test (DB-based, no rr required)
# Prerequisites: codetracer-solana-recorder binary
# Set CODETRACER_SOLANA_RECORDER_PATH to override the binary path.
test-solana-flow:
  #!/usr/bin/env bash
  set -e
  echo "Running Solana/SBF flow integration test..."
  SOLANA_RECORDER="${CODETRACER_SOLANA_RECORDER_PATH:-../codetracer-solana-recorder/target/debug/codetracer-solana-recorder}"
  if [ -f "$SOLANA_RECORDER" ]; then
    export CODETRACER_SOLANA_RECORDER_PATH="$(realpath "$SOLANA_RECORDER")"
  fi
  cd src/db-backend && cargo nextest run --no-capture --run-ignored all solana_flow_dap
  echo "Solana flow test passed!"

# PolkaVM flow/omniscience integration test (DB-based, no rr required)
# Prerequisites: codetracer-polkavm-recorder binary
# Set CODETRACER_POLKAVM_RECORDER_PATH to override the binary path.
test-polkavm-flow:
  #!/usr/bin/env bash
  set -e
  echo "Running PolkaVM flow integration test..."
  POLKAVM_RECORDER="${CODETRACER_POLKAVM_RECORDER_PATH:-../codetracer-polkavm-recorder/target/debug/codetracer-polkavm-recorder}"
  if [ -f "$POLKAVM_RECORDER" ]; then
    export CODETRACER_POLKAVM_RECORDER_PATH="$(realpath "$POLKAVM_RECORDER")"
  fi
  cd src/db-backend && cargo nextest run --no-capture --run-ignored all polkavm_flow_dap
  echo "PolkaVM flow test passed!"

# Cairo/StarkNet flow/omniscience integration test (DB-based, no rr required)
# Prerequisites: codetracer-cairo-recorder binary
# Set CODETRACER_CAIRO_RECORDER_PATH to override the binary path.
test-cairo-flow:
  #!/usr/bin/env bash
  set -e
  echo "Running Cairo flow integration test..."
  CAIRO_RECORDER="${CODETRACER_CAIRO_RECORDER_PATH:-../codetracer-cairo-recorder/target/debug/codetracer-cairo-recorder}"
  if [ -f "$CAIRO_RECORDER" ]; then
    export CODETRACER_CAIRO_RECORDER_PATH="$(realpath "$CAIRO_RECORDER")"
  fi
  cd src/db-backend && cargo nextest run --no-capture --run-ignored all cairo_flow_dap
  echo "Cairo flow test passed!"

# Circom flow/omniscience integration test (DB-based, no rr required)
# Prerequisites: codetracer-circom-recorder binary, circom compiler
# Set CODETRACER_CIRCOM_RECORDER_PATH to override the binary path.
test-circom-flow:
  #!/usr/bin/env bash
  set -e
  echo "Running Circom flow integration test..."
  CIRCOM_RECORDER="${CODETRACER_CIRCOM_RECORDER_PATH:-../codetracer-circom-recorder/target/debug/codetracer-circom-recorder}"
  if [ -f "$CIRCOM_RECORDER" ]; then
    export CODETRACER_CIRCOM_RECORDER_PATH="$(realpath "$CIRCOM_RECORDER")"
  fi
  cd src/db-backend && cargo nextest run --no-capture --run-ignored all circom_flow_dap
  echo "Circom flow test passed!"

# Leo/Aleo flow/omniscience integration test (DB-based, no rr required)
# Prerequisites: codetracer-leo-recorder binary, leo compiler
# Set CODETRACER_LEO_RECORDER_PATH to override the binary path.
test-leo-flow:
  #!/usr/bin/env bash
  set -e
  echo "Running Leo flow integration test..."
  LEO_RECORDER="${CODETRACER_LEO_RECORDER_PATH:-../codetracer-leo-recorder/target/debug/codetracer-leo-recorder}"
  if [ -f "$LEO_RECORDER" ]; then
    export CODETRACER_LEO_RECORDER_PATH="$(realpath "$LEO_RECORDER")"
  fi
  cd src/db-backend && cargo nextest run --no-capture --run-ignored all leo_flow_dap
  echo "Leo flow test passed!"

# Reproduces the WDIO leo-deep ``can search the calltrace for compute``
# failure (``DAP request timeout``) against a locally-recorded leo
# trace.  Mirrors the WDIO sequence (set breakpoint -> continue ->
# load flow -> search calltrace).
#
# Set CODETRACER_LEO_RECORDER_PATH to override the binary path.
test-leo-search-calltrace:
  #!/usr/bin/env bash
  set -e
  echo "Running Leo searchCalltrace integration test..."
  LEO_RECORDER="${CODETRACER_LEO_RECORDER_PATH:-../codetracer-leo-recorder/target/debug/codetracer-leo-recorder}"
  if [ -f "$LEO_RECORDER" ]; then
    export CODETRACER_LEO_RECORDER_PATH="$(realpath "$LEO_RECORDER")"
  fi
  cd src/db-backend && cargo nextest run --no-capture --run-ignored all leo_search_calltrace
  echo "Leo searchCalltrace test passed!"

# Tolk/TON flow/omniscience integration test (DB-based, no rr required)
# Prerequisites: codetracer-ton-recorder binary
# Set CODETRACER_TON_RECORDER_PATH to override the binary path.
test-tolk-flow:
  #!/usr/bin/env bash
  set -e
  echo "Running Tolk/TON flow integration test..."
  TOLK_RECORDER="${CODETRACER_TON_RECORDER_PATH:-../codetracer-ton-recorder/target/debug/codetracer-ton-recorder}"
  if [ -f "$TOLK_RECORDER" ]; then
    export CODETRACER_TON_RECORDER_PATH="$(realpath "$TOLK_RECORDER")"
  fi
  cd src/db-backend && cargo nextest run --no-capture --run-ignored all tolk_flow_dap
  echo "Tolk flow test passed!"

# Aiken/Cardano flow/omniscience integration test (DB-based, no rr required)
# Prerequisites: codetracer-cardano-recorder binary
# Set CODETRACER_AIKEN_RECORDER_PATH to override the binary path.
test-aiken-flow:
  #!/usr/bin/env bash
  set -e
  echo "Running Aiken/Cardano flow integration test..."
  AIKEN_RECORDER="${CODETRACER_AIKEN_RECORDER_PATH:-../codetracer-cardano-recorder/target/debug/codetracer-cardano-recorder}"
  if [ -f "$AIKEN_RECORDER" ]; then
    export CODETRACER_AIKEN_RECORDER_PATH="$(realpath "$AIKEN_RECORDER")"
  fi
  cd src/db-backend && cargo nextest run --no-capture --run-ignored all aiken_flow_dap
  echo "Aiken flow test passed!"

# Cadence/Flow flow/omniscience integration test (DB-based, no rr required)
# Prerequisites: codetracer-flow-recorder binary, cadence-trace-helper Go binary
# Set CODETRACER_CADENCE_RECORDER_PATH to override the binary path.
test-cadence-flow:
  #!/usr/bin/env bash
  set -e
  echo "Running Cadence/Flow flow integration test..."
  CADENCE_RECORDER="${CODETRACER_CADENCE_RECORDER_PATH:-../codetracer-flow-recorder/target/debug/codetracer-flow-recorder}"
  if [ -f "$CADENCE_RECORDER" ]; then
    export CODETRACER_CADENCE_RECORDER_PATH="$(realpath "$CADENCE_RECORDER")"
  fi
  cd src/db-backend && cargo nextest run --no-capture --run-ignored all cadence_flow_dap
  echo "Cadence flow test passed!"

# Full Stylus integration test: recording + trace content verification (requires Arbitrum devnode)
# This runs Tier 1 (recording) and Tier 2 (trace analysis) together.
# Set STYLUS_FIXTURE_OUTPUT_DIR to export the trace for VS Code extension UI tests.
test-stylus-flow-full:
  #!/usr/bin/env bash
  set -e
  echo "Running Stylus full integration test (recording + trace analysis)..."
  echo "NOTE: Requires Arbitrum devnode running at localhost:8547"
  cd src/db-backend && cargo nextest run --no-capture --run-ignored all test_stylus_trace_analysis
  echo "Stylus full integration test passed!"

# Noir real-recording integration tests (backend-manager, requires nargo + db-backend)
test-noir-real-recordings:
  #!/usr/bin/env bash
  set -e
  echo "Running Noir real-recording integration tests..."
  cd src/backend-manager && cargo nextest run --no-capture --run-ignored all test_real_noir
  echo "Noir real-recording tests passed!"

# ====
# All flow/omniscience integration tests for all languages and versions

test-flow-all:
  #!/usr/bin/env bash
  set -e
  echo "╔════════════════════════════════════════════════════════════╗"
  echo "║ Running all flow integration tests for all languages       ║"
  echo "╚════════════════════════════════════════════════════════════╝"
  echo ""
  just test-nim-flow-all
  echo ""
  just test-rust-flow-all
  echo ""
  just test-python-flow
  echo ""
  just test-ruby-flow
  echo ""
  just test-noir-flow
  echo ""
  just test-wasm-flow
  echo ""
  just test-masm-flow
  echo ""
  just test-sway-flow
  echo ""
  just test-move-flow
  echo ""
  just test-solana-flow
  echo ""
  just test-polkavm-flow
  echo ""
  just test-cairo-flow
  echo ""
  just test-circom-flow
  echo ""
  just test-leo-flow
  echo ""
  just test-tolk-flow
  echo ""
  just test-aiken-flow
  echo ""
  just test-cadence-flow
  echo ""
  echo "╔════════════════════════════════════════════════════════════╗"
  echo "║ All flow integration tests passed!                         ║"
  echo "╚════════════════════════════════════════════════════════════╝"

# ====
# Cross-repo integration tests (requires codetracer-native-backend)
# These tests build/find ct-native-replay from the native-backend repo and run
# the flow integration tests against it.

cross-test:
  bash scripts/run-cross-repo-tests.sh all

cross-test-nim-flow:
  bash scripts/run-cross-repo-tests.sh nim-flow

cross-test-rust-flow:
  bash scripts/run-cross-repo-tests.sh rust-flow

cross-test-go-flow:
  bash scripts/run-cross-repo-tests.sh go-flow

# Note: cross-repo sibling revisions are no longer pinned in repo-local files.
# They are resolved from the repo-workspaces workspace lock via
# scripts/resolve-sibling-rev.sh (see
# codetracer-specs/Testing/Cross-Repo-CI-Integration.md). To test against a
# specific sibling revision, set the RR_BACKEND_REF override or use the
# workflow_dispatch inputs.

# PLAT-45: regenerate the desktop's default layout from the ONE shared default
# arrangement (`headless_app/layout_model.sharedDefaultLayout()`). The committed
# `src/config/default_layout.json` is this recipe's output; never edit it by
# hand — `ci/test/default-layout-fresh.sh` (run by `ci/lint/nim.sh`) fails when
# the two differ.
generate-default-layout:
    #!/usr/bin/env bash
    set -euo pipefail
    scratch="$(mktemp -d)"
    trap 'rm -rf "$scratch"' EXIT
    # A node program: the per-mode derivation it runs is the desktop's own
    # JavaScript (`index/mode_default_layout.modeDefaultLayout`).
    nim js -d:nodejs --hints:off --warnings:off --nimcache:"$scratch/nimcache" \
      -o:"$scratch/generate_default_layout.js" \
      src/frontend/headless_app/generate_default_layout.nim
    node "$scratch/generate_default_layout.js" --out=.
    echo "wrote src/config/default_layout.json and src/frontend/headless_app/shared_default_layout.generated.json"

# Regenerate BOTH consumers of codetracer-design-system from the pinned
# submodule revision, in one resolver run: the desktop's stylus and the
# terminal front-end's resolved token module (`design_tokens.nim`).
# `ci/test/design-tokens-fresh.sh` is the gate that says when this is owed.
sync-design-tokens:
    rm -rf ./src/frontend/styles/generated
    mkdir -p ./src/frontend/styles/generated
    bash scripts/tokens-to-styl.sh \
      ./libs/codetracer-design-system \
      ./src/frontend/styles/generated \
      --nim-out ./src/frontend/styles/generated/design_tokens.nim \
      --editor-theme ./src/public/third_party/monaco-themes/themes/customThemes/json

# One-time developer machine setup. Configures the local environment for
# iterative development of CodeTracer, including BPF script development.
#
# Sets up:
# - ct on PATH and .desktop file (non-privileged)
# - BPF capabilities on a local bpftrace copy so you can run and iterate
#   on BPF collection scripts without sudo
#
# On NixOS, BPF capabilities are managed by security.wrappers (see
# nix/packages/codetracer-appimage/nixos-module.nix). This target detects
# NixOS and skips the manual setcap step accordingly.
#
# Pass --without-bpf to skip BPF setup:
#   just developer-setup --without-bpf
# ====
# ViewModel headless tests (Nim)
#
# These tests exercise the ViewModel layer (signals, stores, VMs) without
# a browser or Electron.  They run with both the native (C) and JavaScript
# backends to catch platform-specific bugs like JS serialization issues.
#
# Skip patterns (both backends):
#   integration/real_backend_test  — requires stdio_backend (native process spawning)
#   integration/language_smoke_test — requires headless_session + ct binary
#   multi-replay/multi_session_test — requires headless_session
#   noir-space-ship/noir_space_ship_test — requires headless_session
#
# JS-backend-only skip:
#   agentic-coding/*  — these tests import std/osproc (native process
#     spawning) which cannot compile under `nim js` (osproc exports
#     quoteShell, unavailable on the JS target). They run on the native
#     backend only; the native lane covers them.
#
# `vm-test-prereqs` runs as a prerequisite so isonim's
# build/tailwind-styles.json exists before any test compile — views and
# session-chrome tests transitively `staticRead` it at Nim compile time
# (see isonim/src/isonim/dsl/tailwind.nim), an uncatchable error if the
# file is missing. This is the same tailwind-extract step that the heavier
# `build-once` runs first, factored out so the lightweight ViewModel test
# lanes don't pull in the full reprobuild frontend build. CI logs are
# captured under test-logs/ for the Full Log Preservation policy
# (ci-workflow-standards.md).

# Generate isonim's build/tailwind-styles.json (compile-time staticRead
# dependency of the ViewModel tests' isonim imports). Idempotent; cheap.
vm-test-prereqs:
  #!/usr/bin/env bash
  set -euo pipefail
  # Same tailwind-extract step build-once runs first, factored into a
  # shared script so the style map scans CodeTracer's frontend .nim
  # sources (not just isonim's recognized files).
  bash scripts/build-tailwind.sh

# Compile and run all ViewModel headless tests with the native (C) backend.
test-vm-native: vm-test-prereqs
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-vm-native.log) 2>&1
  # Which files this lane runs, and which flags they need, is
  # ci/lib/test-lane-files.sh; how a run is compiled, executed and classified
  # is ci/lib/run-nim-test-lane.sh.  Both details used to live inline here, in
  # a loop that five other recipes had each copied and then drifted from.
  #
  # Two behaviours that were hard-won and now live in the runner, so every lane
  # gets them:
  #
  #   * Compile and run are SEPARATE steps.  As one `nim c -r` they were not:
  #     `welcome_screen_vm_test` compiles perfectly and then dies at process
  #     start with `could not load: libsqlite3.so(|.0)` because it dlopen's
  #     sqlite through db_connector.  The old reporting called that a "COMPILE
  #     ERROR" and printed only lines matching `Error:` — which that diagnostic
  #     does not match, so the one line naming the missing library was thrown
  #     away and all anybody saw was `execution of an external program failed`.
  #
  #   * The RUN inherits CT_LD_LIBRARY_PATH (the dev shell's
  #     sqlite/pcre/glib/openssl/zstd set); the COMPILE does not, so those
  #     libraries never get in front of the Nim compiler's own loader path.
  bash ci/lib/run-nim-test-lane.sh vm-native

# Compile and run JS-compatible ViewModel headless tests via nim js + node.
# Skips tests that require native process spawning (stdio_backend, headless_session).
# Also skips request-panel/demo_recipe_vm_test.nim (RS-M4),
# request-panel/python_request_panel_vm_test.nim (RS-M5),
# request-panel/ruby_request_panel_vm_test.nim (RS-M6),
# request-panel/php_request_panel_vm_test.nim (RS-M7),
# request-panel/elixir_request_panel_vm_test.nim (RS-M8),
# request-panel/js_request_panel_vm_test.nim (RS-M9),
# request-panel/native_request_panel_vm_test.nim (RS-M10),
# request-panel/remote_request_panel_vm_test.nim (RS-M11) and
# request-panel/request_span_conformance_test.nim (RS-M12, which reads all six
# of those containers at once): the first writes a
# real `.ct` container with the canonical Nim writer, the next six read one
# recorded by the Python, Ruby, PHP, BEAM and JS recorders and by `ct-mcr`,
# and all seven link zstd through a C FFI that has no `nim js` equivalent.
# RS-M11's is excluded for a different reason: it replays a delta capture and
# the span-stream ground truth from disk, and `std/os` file reads are not
# available on the `nim js` backend.
# They run in test-vm-native and are registered in release_gate.nim's
# CoreViewModelGateTests.
test-vm-js: vm-test-prereqs
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-vm-js.log) 2>&1
  # Same runner as the native lane; ci/lib/test-lane-files.sh derives this
  # lane's file set FROM the native lane's, minus what cannot compile or run
  # under `nim js`, so the two can no longer disagree about the shared part.
  #
  # `-d:nodejs` is applied by the runner and is load-bearing, not decoration.
  # Nim auto-defines `nodejs` only for `nim js -r`; this lane compiles and runs
  # as separate steps, so without the explicit define
  # `std/exitprocs.setProgramResult` is undeclared, `std/unittest` substitutes
  # a no-op, and node exits 0 even when a test fails.  The compiler says so:
  #
  #     unittest.nim: Warning: setProgramResult not available on platform,
  #       unittest will not give failing exit code on test failure
  #
  # and the old `>/dev/null 2>&1` on the compile threw that warning away.
  bash ci/lib/run-nim-test-lane.sh vm-js

# Run ViewModel headless tests on both native and JS backends.
test-vm: test-vm-native test-vm-js

# ====
# Lanes converted from hand-maintained path lists to DISCOVERY.
#
# Everything below shares one file selector (ci/lib/test-lane-files.sh), and
# every lane it does not mark recipe-owned (`test_lane_recipe`) shares one runner
# (ci/lib/run-nim-test-lane.sh).  A recipe-owned lane, such as
# `test-book-isonim` below, keeps its own recipe, and the runner refuses it by
# name rather than running it differently.  That split is the point: a lane is now
# DATA — "this directory, this pattern, these flags" — so a new test file in a
# covered directory is picked up by its lane with nobody editing anything, and
# `just test-lane-coverage` fails BY NAME on any test-shaped file that still
# matches no lane.
#
# Before this existed, 61 test-shaped `.nim` files carrying real `suite`/`test`
# blocks ran in no lane at all, including all five `src/common/*_test.nim` —
# among them `trace_index_test.nim`, the M-REC-8 recording-id identity suite
# the artifact store's id decision rests on — and every
# `src/ct_test/incremental/test_*.nim`.  `src/ct/utilities/zip_test.nim` had
# rotted into a file that did not even parse, which is what happens to code
# nothing compiles.
#
# ---------------------------------------------------------------------------
# DEFERRED, AND SAY SO: TEN OF THE 13 RECIPES NAMED BELOW ARE IN NO PIPELINE
# YET.
# ---------------------------------------------------------------------------
# "Picked up by its lane" is NOT the same as "runs in CI", and for ten of the
# thirteen the second is currently false: no workflow, no entry in
# ci/verdict/required-jobs.txt, and no aggregate recipe invokes them.
#
# TWO MOVED OUT OF THIS LIST ON 2026-09-20 (PLAT-33): `test-vm-collab-units`
# and `test-vm-collab-integration` are named by the `viewmodel-tests` job in
# .github/workflows/codetracer.yml, each under `if: ${{ !cancelled() }}`, and
# both are green.  See the correction below about the reasons this paragraph
# used to give for their being red — not one of the three was right, which is
# the lesson rather than the repair: a lane nobody runs is a lane whose
# FAILURE REASONS also go stale.
#
# The remaining exception is `test-lane-coverage` — `ci/lint/nim.sh` runs its script
# (`ci/test/test-lane-coverage.sh`) as part of the `lint-nim` job, and
# `lint-nim` IS listed in ci/verdict/required-jobs.txt.  That is repeated in
# the promotable list further down; both statements are meant to agree.
#
# For HOW MUCH of the tree the deferral leaves dark, count it rather than
# trusting a number written here — the figures that used to stand in this
# paragraph (76 dark of 220 resolved, 144 reachable) were all stale against
# the very command they cited.  Run:
#
#   source ci/lib/test-lane-files.sh && test_lane_all_files | wc -l
#
# for every file the lane library resolves.  The reachable share is whatever
# the lanes behind `just test-vm`, `test-cli-record`, `test-ct-trace-units`,
# `test-mcr-enrichment-units`, `test-m16-release-gate`, `test-ct-providers`,
# `test-visual-replay-gate`, `test-vm-recorder-gated` and
# `test-no-sidecar-manifests` resolve to; the rest are in lanes no pipeline
# runs.  A reader who assumed otherwise would be repeating this campaign's own
# mistake one level up, so it is written down here rather than left to be
# discovered.
#
# WHY it is deferred: six of these lanes are red for reasons that are not
# theirs to fix, and wiring a red lane into a required job breaks every build
# for everybody:
#
#   test-frontend-units          cross_process_origin_vm_test replays the
#                                `cross-process-three-trace` recording (the
#                                JS + WASM + Node demo, not rr/MCR), which
#                                scripts/materialize-recording.sh produces
#                                from the tree and which needs ct-instrument,
#                                session-manager and a built
#                                codetracer-js-recorder.  The recipe now
#                                builds all three
#                                (scripts/provision-cross-process-recording.sh)
#                                and the suite passes 8/8 with them; it fails,
#                                naming the sibling, when one is not checked
#                                out, so a CI lane must check out both
#                                siblings first.  idle_timeout_integration_test
#                                needs the built host
#                                ($CODETRACER_PREFIX/server_index.js), so the
#                                recipe also runs scripts/build-once.sh and
#                                points CODETRACER_PREFIX at the tree build-once
#                                reports building.  Before that, the dev env's
#                                src/build-<type>-repro prefix overrode the
#                                recipe's default, and the suite reported DID NOT RUN.  With
#                                both fixes, and the suite waiting for the
#                                host to bind instead of sleeping, the lane
#                                was measured green under `repro exec` on one
#                                Linux host (2026-10-23); macOS and Windows
#                                are unmeasured.  A CI job for it must check
#                                out and build those siblings and pay for a
#                                full build-once.
#   (test-vm-collab-units)       FIXED, PLAT-33.  The drift was real and the
#                                FIGURE was not: 32 unclassified and 0 stale,
#                                not "30 unclassified, 1 stale".  Eighteen of
#                                the thirty-two were `SourceVM`, which had
#                                never had a registry row at all.
#   (test-vm-collab-integration) FIXED, PLAT-33 — and NOT for the reason this
#                                list gave.  `libgpui_nim_shim.so` was built;
#                                all four of `test_collab_m8_cross_frontend`'s
#                                cases died in a repo-root probe looking for a
#                                `nim.cfg` this repository does not have.  A
#                                second red nobody had recorded at all cost
#                                `test_collab_webrtc` two of four cases: it
#                                searched $PATH for Chromium while the dev
#                                shell's sits under $PLAYWRIGHT_BROWSERS_PATH,
#                                where FOUR ci/test/*.sh gates already look
#                                (and twelve non-shell files besides; the
#                                figure read "five" until it was counted).
#   test-ct-test-incremental     test_io_mon_readfiles_materialized asserts an
#                                insertion order the impl returns sorted
#   test-vm-gui-headless         noir_space_ship_test: recorded traces come
#                                back "unrecognized format"; real_backend_test
#                                needs the Python recorder installed
#   test-ct-test-incremental-e2e needs a buildable Python recorder sibling
#
# `test-online-sharing-compile` was the seventh until AS-2
# (Sharing/Artifact-Store.milestones.org) brought `online_sharing_test.nim`'s
# call sites up to date; it is green now, and the three signatures it had
# rotted against were the same three defects AS-2 closed (a `uploadTrace` that
# never returned, a `fileId` holding two namespaces, and a `downloadKey`
# nothing assigned).  Its lane still never RUNS the file — a live round-trip
# against the production sharing service must not — only compiles it.
#
# The five that are GREEN today and could be promoted as-is:
#   test-common-units  test-ct-cli-units  test-book-isonim
#   test-online-sharing-compile
#   test-lane-coverage (already runs, via ci/lint/nim.sh)
#
# `test-vm-unit` LEFT that list on 2026-09-01, and `test-vm-unit-js` with it,
# because Edit-Mode-Toolbar.md's three specifying suites landed ahead of the
# implementation they specify.  `viewmodel/viewmodels/edit_mode_toolbar.nim`
# has since landed and 24 of those 27 checks went green.  **Both lanes are
# still red, on 3 checks, and both are still NOT promotable** — the count is
# down, the reason has changed, and neither is zero:
#
#   src/frontend/viewmodel/tests/unit/test_edit_mode_toolbar_languages.nim
#       17 OK, 0 FAILED   <- green; its ledger row was deleted
#   src/frontend/viewmodel/tests/unit/test_edit_mode_toolbar_model.nim
#       16 OK, 1 FAILED
#   src/frontend/viewmodel/tests/unit/test_noir_build_diagnostics.nim
#       4 OK, 2 FAILED
#
# All three remaining reds are DEFECTIVE ASSERTIONS, not missing product code,
# and each is diagnosed at the line and in the ledger row.  Two require a
# per-line pure function to know a severity and a message that `nargo` puts on
# the line ABOVE it; the third asserts `declared.build.command != "cargo"`
# against a fixture whose every task runs `cargo`.  The behaviour all three are
# about IS asserted and green elsewhere in the same files.
#
# They were left failing rather than relaxed to fit.  Correcting an assertion
# is a decision for whoever owns the suite, and a lane made green by softening
# the check that caught something is worth less than a red one.
#
# Rows, evidence and the retirement condition:
# codetracer-specs/Testing/Known-Test-Failures.md, "Specifying suites".
# Mutation arms: src/frontend/viewmodel/tests/unit/run-edit-mode-toolbar-mutations.py
# (17/18 arms remain; M9 retired with the expired starting-state check it
#  killed.  17/17 killed, each by its own named check, on both backends.)
#
# DO NOT make these lanes green by deleting or skipping a suite.  If one is in
# your way, the answer is in the ledger row, and `release_gate.nim` will fail
# the m16 lane if you try — all three are registered in CoreViewModelGateTests
# for precisely that reason.
# (`test-lanes` is the thirteenth recipe; it prints lane contents and runs
#  nothing, so it is neither red nor promotable.)
#
# What IS closed regardless of the above: the guard.  `test-lane-coverage`
# runs in the `lint-nim` job, so a NEW dark file is caught on every push even
# while these lanes wait for a pipeline.  The deferral is about running the
# 61 rescued files in CI, not about the class staying closed.

# The guard that closes the class: every test-shaped Nim file must be run by a
# lane or declare, in itself, that it is not a test of this repo.  Pure bash +
# git, no toolchain, runs in about a second — it is wired into `ci/lint/nim.sh`
# so the answer arrives in the lint stage rather than after a build.
test-lane-coverage:
  bash ci/test/test-lane-coverage.sh

# PLAT-2's verification gate, and the contract suite that proves it can say no.
# Both are pure bash (the contract suite additionally uses `nim check` for the
# purity arm, and says NOT RUN by name if `nim` is absent), and both are wired
# into `ci/lint/nim.sh`; this recipe exists so a developer can run them without
# the whole lint stage.
test-value-presentation-boundary:
  #!/usr/bin/env bash
  set -euo pipefail
  bash ci/test/value-presentation-boundary-test.sh
  bash ci/test/value-presentation-boundary.sh

# PLAT-6's layer rule, enforced: the DECISION half of each declared
# decide/perform pair under `src/frontend/tui/` does no I/O — no effectful
# import, no `host/` import, no I/O call site.  Pure bash, about a second, and
# it carries its own positive controls (a real `app/` module that DOES import
# `std/os`, and the two performers that DO make the calls), so a scanner that
# had stopped matching reddens rather than reporting a clean sweep.  Wired into
# `ci/lint/nim.sh`; this recipe is for running it alone.
test-tui-layer-split-boundary:
  bash ci/test/tui-layer-split-boundary.sh

# PLAT-7's plugin boundary: a declared plugin cannot reach a raw `isonim`
# reactive primitive, so Extensibility-Model.md §5.3's synchronous-effect budget
# is enforcement rather than advice.  `codetracer_plugin.nim` filters the ten
# denied names out of the facade with `export … except`, which stops the
# unqualified spelling at compile time; this gate stops the module-qualified one
# that `except` cannot filter, and the direct import of
# `isonim/core/{computation,owner}` or of the wider `codetracer_embed`.  Its
# positive controls run through the rule's own predicates.  Wired into
# `ci/lint/nim.sh`; this recipe runs the guard and its contract suite alone.
test-plugin-reactive-boundary:
  #!/usr/bin/env bash
  set -euo pipefail
  bash ci/test/plugin-reactive-boundary-test.sh
  bash ci/test/plugin-reactive-boundary.sh

# Print what each lane runs, without running anything.  Useful when deciding
# where a new test file belongs.  A recipe-owned lane (`test_lane_recipe`)
# also prints the recipe that runs it: ci/lib/run-nim-test-lane.sh refuses it.
test-lanes:
  #!/usr/bin/env bash
  set -euo pipefail
  source ci/lib/test-lane-files.sh
  while read -r lane; do
    printf '%s — %s\n' "$lane" "$(test_lane_description "$lane")"
    recipes="$(test_lane_recipe "$lane")"
    if [ -n "$recipes" ]; then
      printf '    (run by: just %s)\n' "${recipes// /, just }"
    fi
    test_lane_files "$lane" | sed 's/^/    /'
  done < <(test_lane_ids)

# The configuration schema's own suite, in `just test` (the `test-non-gui` CI
# job). `config_test.nim` parses the UNMODIFIED shipped `default_config.yaml`
# against `ConfigObject`: when the two drift, a fresh install's first run
# takes `loadConfig`'s schema-error path. It is one of `common-units`' files,
# but that lane is not in any CI job, so the drift that added
# `editor.gutter.style` to the default and not to the schema (c1dbc860) went
# unseen. `config_no_replace_test.nim` holds `loadConfig` to never moving,
# writing or replacing a user's file that does not load. Each file runs
# through the lane runner with the lane's own flags.
test-config-schema:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-config-schema.log) 2>&1
  for f in src/common/config_test.nim src/common/config_no_replace_test.nim; do
    bash ci/lib/run-nim-test-lane.sh common-units --file "$f"
  done

# src/common unit suites.  ALL FIVE ran in no lane until this recipe existed,
# `trace_index_test.nim` — the M-REC-8 recording-id identity suite — among them.
test-common-units:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-common-units.log) 2>&1
  bash ci/lib/run-nim-test-lane.sh common-units

# The `ct` CLI's unit suites outside src/ct/trace: the three
# src/ct/launch/*_test.nim, src/ct/test_sourcemap.nim and
# src/ct/utilities/zip_test.nim.  Needs `--mm:refc` because src/ct/sourcemap.nim
# calls `GC_disable`, which does not exist under ORC.
test-ct-cli-units:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-ct-cli-units.log) 2>&1
  bash ci/lib/run-nim-test-lane.sh ct-cli-units

# src/frontend/tests suites that compile with the C backend.  Six of the eight
# files in that directory ran nowhere; the other two are `just test-frontend-js`.
test-frontend-units:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-frontend-units.log) 2>&1
  # `idle_timeout_integration_test.nim` launches the real `ct host` (node +
  # server_index.js) and finds it through `codetracerExeDir`, which resolves
  # from CODETRACER_PREFIX outside the `ct` entrypoint.  Without this the
  # lookup lands in the nimcache directory the test binary happens to sit in,
  # server_index.js is not there, and the suite reports six failures rather
  # than the skip it intends -- `std/unittest`'s `skip()` MARKS a case but does
  # not leave its body, so each guarded test ran on anyway.  Pointing at the
  # build tree makes all seven cases run for real.
  #
  # WHICH build tree is the one scripts/build-once.sh builds, and the recipe
  # asks it rather than guessing.  It used to export
  # `${CODETRACER_PREFIX:-$PWD/src/build-debug}`, a tree nothing builds any
  # more (the repro dev env set CODETRACER_PREFIX to src/build-<type>-repro, so
  # the default never applied under `repro exec`, and a tree built elsewhere
  # left the suite with no server_index.js: DID NOT RUN, and the lane exited 1).
  # build-once publishes the output root it resolved through
  # CODETRACER_BUILD_ENV_FILE, the contract scripts/build.sh reads, so the
  # prefix follows the build on every host.
  ct_build_env_file="$(mktemp "${TMPDIR:-/tmp}/codetracer-build-env.XXXXXX")"
  # Removed on every exit, including a failed build that stops the recipe.
  trap 'rm -f "$ct_build_env_file"' EXIT
  CODETRACER_BUILD_ENV_FILE="$ct_build_env_file" bash scripts/build-once.sh
  # shellcheck source=/dev/null
  . "$ct_build_env_file"
  : "${CT_BUILD_OUT_ROOT:?scripts/build-once.sh published no CT_BUILD_OUT_ROOT}"
  export CODETRACER_PREFIX="$PWD/$CT_BUILD_OUT_ROOT"
  echo "test-frontend-units: CODETRACER_PREFIX=$CODETRACER_PREFIX (the tree build-once built)"
  # `cross_process_origin_vm_test.nim` replays the `cross-process-three-trace`
  # recording, which is not committed: scripts/materialize-recording.sh
  # produces it from this tree on first use and refuses without
  # `ct-instrument`, `session-manager` and a built codetracer-js-recorder.
  # Nothing on this recipe's path built them, so the suite failed 3 of its 4
  # cases on every host that had not built them by hand.  Provision them here;
  # a sibling that is not checked out or does not build fails the recipe,
  # naming it, before any suite runs.  The script prints the session-manager
  # path because cargo may have put it under CARGO_TARGET_DIR, where the
  # materialiser does not look.
  CODETRACER_RECORD_WEB_BIN="$(bash scripts/provision-cross-process-recording.sh)"
  export CODETRACER_RECORD_WEB_BIN
  bash ci/lib/run-nim-test-lane.sh frontend-native-units

# ViewModel unit suites under src/frontend/viewmodel/tests/unit that are
# neither recorder-gated nor collab.  Discovery: anything added to that
# directory lands here without an edit.
test-vm-unit: vm-test-prereqs
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-vm-unit.log) 2>&1
  bash ci/lib/run-nim-test-lane.sh vm-unit

# The docking-layout package's own suites (libs/ct-docking-layout/tests), with
# nothing of CodeTracer's on the path, and the proof that a package module
# reaching into CodeTracer would not compile.
test-docking-layout:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-docking-layout.log) 2>&1
  bash ci/lib/run-nim-test-lane.sh docking-layout
  bash ci/test/docking-layout-standalone.sh

# `vm-unit-js` runs the ViewModel suites whose subject ships under `nim js`,
# and only those: the script builds every bundle that ships under `nim js`
# (the renderer shell, the main process and `ct host`, the subwindow, the
# VS Code host and panel, BlockTracer's Embed SDK) with `--genDeps:on` and
# holds `_TLF_VM_UNIT_JS_NOT_SHIPPED` against their module graphs both ways.
test-vm-unit-js-scope:
  bash ci/test/vm-unit-js-ships-under-nim-js.sh

# The same Tier-1 ViewModel suites under `nim js` + node.
#
# Front-End-Architecture.md §6 asks for the pyramid "run on both the C and JS
# backends", and `test-vm-unit` is a C lane while `test-vm-js` reaches only
# `src/tests/gui/tests` — so until this recipe existed every suite under
# `viewmodel/tests/unit` ran on one backend of the two, including the Embed
# SDK's own conformance suite.  That is not a rounding error for a web
# debugger: the first run of this lane found `DebuggerSession.launch`
# reporting `dspReady` for a launch the backend had refused, because
# `async_compat.onComplete` queues callbacks on JS and runs them inline on
# native.  ci/lib/test-lane-files.sh carries the file-by-file reasoning.
test-vm-unit-js: vm-test-prereqs
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-vm-unit-js.log) 2>&1
  bash ci/lib/run-nim-test-lane.sh vm-unit-js

# THE THIRD BACKEND (PLAT-17).  The same Tier-1 ViewModel suites compiled to
# wasm32 through Emscripten and run under node.
#
# Architecture/Uniform-WASM-Core.md §2.1.3: the ViewModel suites are
# backend-agnostic — `MockBackendService` and `withFakeTime` — so the
# verification for a WASM core is not new test-writing, it is running the
# EXISTING suites on a third backend and requiring the same results.  §2.1.4
# says what "the same" means, and it is not "green": the same case count and
# the same assertion count as native, with every suite that cannot run named
# with a platform reason.
#
# `just test-vm-unit-wasm-parity` is what ENFORCES that, by running this lane
# and `test-vm-unit` and comparing them file by file.  This recipe on its own
# only says the lane is green, and green is the weaker claim.
#
# Needs the dev shell: `emcc` and `node`.  The runner FAILS rather than skips
# when either is missing — see the note there for why a skippable wasm lane is
# the `vm-js` defect wearing a toolchain check.
test-vm-unit-wasm: vm-test-prereqs
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-vm-unit-wasm.log) 2>&1
  bash ci/lib/run-nim-test-lane.sh vm-unit-wasm

# PLAT-17's verification gate, made mechanical.
#
# Runs `vm-unit` and `vm-unit-wasm` and asserts THREE things the individual
# lanes cannot:
#
#   1. every file both lanes run reports the SAME case count and the SAME
#      declared assertion count.  An EQUALITY, never "at least" and never
#      "both green" — a count that quietly shrinks is this milestone's
#      characteristic defect and an inequality cannot see it;
#   2. the set of files native runs and wasm does not is EXACTLY the six
#      documented in ci/lib/test-lane-files.sh.  A seventh file that stops
#      building reddens by name; a listed file that starts building reddens
#      too, so the list cannot outlive its reason;
#   3. neither lane ran zero files, which is the vacuous-pass guard one level
#      up from the runner's own.
test-vm-unit-wasm-parity: vm-test-prereqs
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-vm-unit-wasm-parity.log) 2>&1
  bash ci/test/vm-unit-wasm-parity.sh

# The contract suite for the two recipes above, in the shape
# ci/test/vm-js-lane-test.sh established for the JS lane and for the same
# reason: a lane that reports results it cannot observe is worse than no lane.
test-vm-unit-wasm-lane-contract:
  #!/usr/bin/env bash
  set -euo pipefail
  bash ci/test/vm-unit-wasm-lane-test.sh

# PLAT-17 deliverable 2: the ViewModel core's footprint under `--mm:orc` on a
# linear-memory target, measured BEFORE any UI is attached, beside the same
# graph's footprint on native.
#
# The numbers are for a reader; what is GRADED is a property — after every
# session is released and ORC has collected, live bytes must be below the
# peak.  On a graph that is cyclic by construction, that is the statement
# that ORC's cycle collector runs at all under wasm32, and a build succeeding
# does not establish it.
test-wasm-footprint:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-wasm-footprint.log) 2>&1
  bash ci/test/wasm-footprint.sh

# PLAT-17's fourth verification signal: a fake-timer chain runs at native
# speed under WASM, which is what says the clock and the dispatcher are inside
# the module rather than deferring to a host loop.
#
# The instrument is a RATIO — simulated ms per wall ms — because the failure
# it exists to catch is a change of MECHANISM and not of speed: a chain that
# reaches a host timer scores about 1, a chain that does not scores four
# orders of magnitude more.
test-wasm-fake-timer:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-wasm-fake-timer.log) 2>&1
  bash ci/test/wasm-fake-timer-speed.sh

# PLAT-18's rejection criterion, re-measured under BOTH optimisation levels.
#
# Separate from `test-wasm-fake-timer` above rather than folded into it: that
# script is one of the six entries in `run-plat17-wasm-mutations.py`'s
# `TOUCHED`, so editing it invalidates eighteen recorded control digests and
# obliges a re-run of every arm graded against it. This is a second consumer
# of the same probe.
#
# Uniform-WASM-Core.md §5 makes "a fake-timer suite runs materially slower
# under WASM" a reason to REJECT adoption, and PLAT-17's own bound 5 says
# every figure it published is a DEBUG build. A rejection criterion evaluated
# only under a build the product does not ship is not evaluated.
test-plat18-fake-timer:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-plat18-fake-timer.log) 2>&1
  bash ci/test/plat18-fake-timer-builds.sh

# The marshalling mutation harness must compile the isonim tree it mutates,
# even when the dev shell exports ISONIM_SRC for another copy.
test-plat18-harness-grades-mutated-tree:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-plat18-harness-grades-mutated-tree.log) 2>&1
  bash ci/test/plat18-harness-grades-the-tree-it-mutates.sh

# PLAT-18 deliverable 2: the vertical slice — the variables pane with the
# 600-member fixture, driven by PLAT-17's core, in a REAL Electron renderer
# against a REAL document.
#
# Three arms in one process, interleaved: the current `nim js` build with
# `WebRenderer`, the same core over a serialised boundary, and the wasm core
# over the same boundary. The middle one is the control that tells "wasm is
# slower" apart from "a serialised boundary is slower".
#
# Needs a display. `xvfb-run` satisfies it and the script uses it when
# `$DISPLAY` is unset; with neither it FAILS (exit 2) rather than skipping,
# for the reason `ci/lib/run-nim-test-lane.sh`'s wasm branch gives.
test-plat18-slice:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-plat18-slice.log) 2>&1
  bash ci/test/plat18-electron-slice.sh

# The same slice over a SECOND pane, Call Trace: 600 calls with their
# arguments, a selection that moves on every step. The driver holds the three
# arms to the same document (`checkParity`) as well as the same row counts.
test-plat18-slice-calltrace:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-plat18-slice-calltrace.log) 2>&1
  CT_P18_PANE=calltrace CT_P18_OUT=test-logs/plat18-slice-calltrace bash ci/test/plat18-electron-slice.sh

# The slice in a BROWSER, not Electron: the built page served over HTTP and
# opened in Playwright's Chromium and Firefox, both panes. The browser
# front-end loads the WebAssembly core this way; Electron only resembles it.
test-plat18-slice-browser:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-plat18-slice-browser.log) 2>&1
  for host in chromium firefox; do
    for pane in variables calltrace; do
      CT_P18_HOST="${host}" CT_P18_PANE="${pane}" \
        CT_P18_OUT="test-logs/plat18-slice-${pane}-${host}" \
        bash ci/test/plat18-electron-slice.sh
    done
  done

# IsoNim's frame renderer — the boundary a WebAssembly ViewModel core draws
# through — on C, nim js and wasm32 (same cases on each), and its applier in
# Chromium and Firefox with real input for every event the panes listen for.
test-frame-renderer-suite:
  bash ci/test/frame-renderer-suite.sh

test-frame-applier-browser:
  bash ci/test/frame-applier-browser.sh

# The browser front-end's WebAssembly ViewModel core (src/frontend/web_core)
# on a real recording served by a real replay-server, in Chromium and
# Firefox, document for document against the same core built with nim js.
# Needs REPLAY_SERVER_BIN and CT_WEB_CORE_RECORDING (a recording folder).
test-web-core-browser:
  bash ci/test/web-core-browser.sh

# The WebAssembly core the desktop build ships (wasm-panes/ beside ui.js)
# boots in a browser page and in Electron's renderer, which has Node
# integration (ci/test/wasm-core-renderer-env.mjs). Needs a desktop build
# (`just build-once`); CODETRACER_BUILD_DIR names another.
test-wasm-core-renderer-env:
  node ci/test/wasm-core-renderer-env.mjs "${CODETRACER_BUILD_DIR:-src/build-debug-repro}/wasm-panes"

# build-once linked the WebAssembly core with this dev shell's Emscripten
# (ci/test/emscripten-agreement-test.sh). Needs a desktop build.
test-emscripten-agreement:
  bash ci/test/emscripten-agreement-test.sh "${CODETRACER_BUILD_DIR:-src/build-debug-repro}/wasm-panes"

# The renderer with the WebAssembly panes (-d:ctWasmPanes): ui.js, and the
# core and its host files in wasm-panes/ beside it. The variables pane, Call
# Trace and the event log are then the wasm core's.
build-wasm-panes output_dir:
  bash ci/lib/web-core-build.sh "{{output_dir}}/wasm-panes"

build-ui-js-wasm-panes output:
  nim \
    -d:chronicles_enabled=off \
    -d:ctRenderer \
    -d:ctWasmPanes \
    --debugInfo:on \
    --lineDir:on \
    --out:{{output}} \
    js src/frontend/ui_js.nim

# The wasm32 developer profile builds the same program as `emcc`: every object
# and the linked module byte-identical, the object cache used and never stale
# after a header change. `ci/lib/wasm-cc.sh` is the wasm lanes' C compiler.
test-wasm-dev-profile:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-wasm-dev-profile.log) 2>&1
  bash ci/test/wasm-dev-profile-test.sh
  bash ci/test/wasm-dev-profile-sysroot-test.sh

# PLAT-18's fifth §5 criterion: the developer loop. One suite, compiled and run
# on all three backends, interleaved, with the cache cleared per arm — which is
# what a developer's edit does.
#
# TWO NUMBERS COME OUT AND THEY ARE DIFFERENT KINDS OF THING: a loose
# REGRESSION GATE that fails the step, and §5's criterion, REPORTED. A decision
# criterion wired into CI reddens every day and trains the next person to
# re-run it.
test-plat18-dev-loop:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-plat18-dev-loop.log) 2>&1
  bash ci/test/plat18-dev-loop.sh

# NS1's compile-time gate: no module of the ViewModel, view, store or platform
# layer may reach the host except through the platform facade.
#
# This is a BUILD property, not a value, so it cannot be a Nim suite: the
# assertion is that certain source does not compile.  ci/test/hostfree-build.sh
# compiles all 119 modules of the surface with the host poisoned, then plants a
# `readFile` and a `startProcess` into a real front-end module and requires each
# to be rejected — and, crucially, requires the same two plants to COMPILE under
# the normal build, without which the first two scenarios would score green
# while the gate did no work at all.
#
# Runtime is dominated by scenario 1's 119 compiles (~15 min).  It is a separate
# recipe rather than a lint step for that reason: ci/lint/nim.sh is the
# sub-second-answers stage, and burying a quarter-hour compile in it is how a
# lint stage stops being run.
#
# NS1 host-free build gate: front-end code cannot reach the host except through the platform facade.
test-hostfree:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-hostfree.log) 2>&1
  bash ci/test/hostfree-build.sh

# Stylus emits an identifier it cannot resolve VERBATIM instead of failing, so
# `color: colors-ui-text-accent` compiles clean, reaches the browser as an
# invalid value, is dropped, and the element inherits whatever is behind it.
# The page renders — it is merely the wrong colour — and nothing reports it.
#
# Three shipped defects in this repo have had exactly that cause: buttons that
# painted blank, the FiraCode rules rendering in a serif face, and the build
# output panel where two text tiers had no colour and painted at 1.05:1. All
# three were found by a person looking at the screen. This is the check that
# was missing, and `components/ns9_panes.styl` already asks for it in prose.
#
# It compiles the stylesheets the build ships (`StylusCssEntryPoints` in
# repro.nim) and reads the OUTPUT: the
# failure mode IS source and output disagreeing silently, so a source-level
# check could only re-implement Stylus and would be wrong exactly where it
# matters. Needs `stylus`, so it runs in the dev shell; ~30s.
test-css-token-resolution:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-css-token-resolution.log) 2>&1
  bash ci/test/css-token-resolution.sh

# A `:has()` that names the `style` attribute is re-evaluated on every
# inline-style write, and one anchored at `:root`/`html` on every inserted
# element; Chromium restyles the whole document each time. The caption bar's
# switch had both shapes and made the Changes panel's 300-file Code tab take
# 45-100 s to mount at 360px. Runs the guard's planted fixtures, compiles the
# shipped stylesheets and reads the OUTPUT (Stylus nesting decides what a
# `&:has()` is anchored at). Needs `stylus`, so it runs in the dev shell.
# See ci/test/css-has-invalidation-guard.py.
test-css-has-invalidation:
  bash ci/test/css-has-invalidation.sh

# Every url() in every shipped stylesheet names a file that exists. A missing
# file compiles clean and paints nothing: two toolbar icons and a FontAwesome
# fallback shipped that way. Runs the guard's planted fixtures, compiles the
# shipped stylesheets and resolves each url() against where the sheet ships
# (`src/build-<type>-repro/frontend/styles`). Needs `stylus` and the
# design-system submodule. See ci/test/css-url-resolution-guard.py.
test-css-url-resolution:
  bash ci/test/css-url-resolution.sh

# The guard above, shown failing. Ten arms: four defects it must report (an
# unresolved token, a theme redefining a token, and a legacy palette leak —
# alone, and beside the retired ceilings file), three legal constructs it must
# not, the two instrument checks that stop an empty stylesheet or an
# unreadable entry-point list scoring as a pass, and the real tree. Hermetic
# and sub-second — synthetic fixtures in a scratch directory, nothing in the
# worktree is touched — except the last arm, which runs the real pipeline
# over the real tree and needs `stylus` (it skips without it).
test-css-token-resolution-contract:
  bash ci/test/css-token-resolution-test.sh

# The desktop's light theme paints its panels, splitters, tabs and the editor's
# ground from the design system's LIGHT palette, and the light editor's text is
# readable on that ground. It shipped painting every one of them with the DARK
# surfaces (#282828 behind the editor, 1.56:1 text) while both themes compiled
# clean. Compiles the two Electron stylesheets and reads the output, like its
# sibling above; needs `stylus`, so it runs in the dev shell; a few seconds.
test-css-light-theme-grounds:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-css-light-theme-grounds.log) 2>&1
  bash ci/test/css-light-theme-grounds.sh

# The thirteen `test_collab_*.nim` suites, split by what they need.  The unit
# half is pure Nim and cheap; the integration/soak half opens real localhost
# sockets and links the GPUI shim, so it is a separate recipe rather than a
# subset of a lane that is supposed to stay fast.
test-vm-collab-units: vm-test-prereqs
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-vm-collab-units.log) 2>&1
  bash ci/lib/run-nim-test-lane.sh vm-collab-units

test-vm-collab-integration: vm-test-prereqs
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-vm-collab-integration.log) 2>&1
  bash ci/lib/run-nim-test-lane.sh vm-collab-integration

# ct-test's incremental engine: seventeen suites, none of which was reachable
# by any recipe or CI script when this lane was written. The count is not
# maintained by hand -- `ci/lib/test-lane-files.sh` discovers them -- and it has
# only ever moved UPWARD: fourteen when written, sixteen under
# `src/ct_test/incremental/` today, plus `src/ct_test/incremental_cli_test.nim`
# one level up, which `ci/test/test-lane-coverage.sh` caught running in no lane
# at all.
test-ct-test-incremental:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-ct-test-incremental.log) 2>&1
  bash ci/lib/run-nim-test-lane.sh ct-test-incremental

# The live-recorder counterpart of the lane above: records with a real Python
# recorder sibling, so it is gated behind having one built.
test-ct-test-incremental-e2e:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-ct-test-incremental-e2e.log) 2>&1
  source scripts/detect-siblings.sh
  bash ci/lib/run-nim-test-lane.sh ct-test-incremental-e2e

# `ct test`'s test-certificate producer and verifier, plus the walker over the
# vendor-neutral conformance vectors.  The walker reads the vectors at the
# revision pinned in src/ct_test/certificate_vectors.pin, with `git archive`
# from the `test-certificates-spec` sibling repo's object store, whatever that
# sibling has checked out.  It FAILS rather than skipping when the sibling is
# absent or does not contain the pin — a conformance suite that quietly passes
# when it found nothing to check is worse than no suite.
# (CT_TEST_CERTIFICATE_VECTORS, pointing at an exported `vectors` directory,
# walks UNPINNED; this recipe and CI never set it.)
test-ct-test-certificates:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-ct-test-certificates.log) 2>&1
  echo "conformance vectors pin: $(cat src/ct_test/certificate_vectors.pin) (src/ct_test/certificate_vectors.pin)"
  # The Nix package's monitor (`ct-io-mon`) is handed every source directory
  # the io-mon this lane builds its monitor from reads. Here because this lane
  # already requires the io-mon sibling (certificate_untracked_reads_test.nim).
  bash ci/test/ct-io-mon-source-inputs.sh
  # Nothing ct or the io-mon monitor build compiles reaches nim-shm-queue.
  # Here for the same reason: this lane already has the io-mon siblings.
  bash ci/test/no-nim-shm-queue-test.sh
  bash ci/lib/run-nim-test-lane.sh ct-test-certificates

# Nothing `ct`, `ct-test` or the io-mon monitor build compiles reaches
# nim-shm-queue: no Nim search path names it, and scripts/build-io-mon.sh builds
# io-mon without it. Needs nim, a C compiler and the io-mon siblings.
test-no-nim-shm-queue:
  bash ci/test/no-nim-shm-queue-test.sh

# CTC-3i: `ct test run` from the Nix package's own `bin/` — the package's
# buildPhase compiles `ct` (refc) and `ct-test` (ORC) side by side, and the
# wrapped `ct` hands the run to `ct-test`, publishes a certificate to a scratch
# store and verifies it. Builds a slice of the package (its `bin/` only); see
# ci/test/nix-package-bin-slice.nix for why. Needs nix, git, go and python3.
test-nix-package-ct-test-run:
  bash ci/test/nix-package-ct-test-run.sh

# Every release recipe that ships `ct-test` also ships the io-mon monitor it
# captures its tests' reads with, where `ct-test` and io-mon look for it:
# `bin/io-mon` and the shim in `lib/`. Reads the recipes and the two lookups'
# source; needs python3 and the io-mon sibling (or IO_MON_REPO).
test-release-recipes-ship-io-mon:
  bash ci/test/release-recipes-ship-io-mon.sh

# `ct test run` from an AppImage-shaped tree and from a build tree laid out by
# scripts/build-io-mon.sh (the tree the macOS app and the Windows installer
# copy) captures its tests' reads with the monitor that tree ships, and
# withholds for an untracked file a test read. Linux; needs nix, nim, git,
# python3, patchelf, lddtree and readelf, dub and ldc (from PATH or nixpkgs),
# and the io-mon siblings.
test-packaged-io-mon-capture:
  bash ci/test/packaged-io-mon-capture.sh --all

# A Linux package is not made without a recorder that records: the check
# build_appimage.sh runs on its finished tree, seen to pass and to fail on a
# small one (no recorder, no native extension, a wazero built without cgo).
# Needs nix, go, rustc, nargo, wazero, ruby and the Ruby and wasm recorder
# siblings.
test-appimage-recorders-check:
  bash ci/test/appimage-recorders-check-test.sh

# `ct` installed through its Nix package into a scratch profile completes in a
# fresh bash, zsh and fish: the package installs `ct completion <shell>`'s
# scripts under its `share/`, and the shells find them through the profile
# alone. Builds the same slice as above unless `CT_NIX_PACKAGE` names the
# package to test (e.g. `.#codetracer`). Needs nix, nim, bash, zsh, fish and
# bash-completion (the CI dev shell has them).
test-nix-installed-ct-completes:
  bash ci/test/e2e-cs-m8d-nix-installed-tool-completes.sh

# Each CodeTracer package carries ct's shell completion where the platform's
# shells look, and `ct` from the .deb and .rpm completes in fresh bash, zsh and
# fish that read only the package's directories. Without arguments the script
# builds a stand-in AppImage around CT_BIN (or the Nix package's ct) and the
# .deb and .rpm from it; the release workflow passes the packages it built.
test-packages-carry-completion-files *args:
  bash ci/test/cs-m8d-packages-carry-completion-files.sh {{args}}

# Nim tracing from a packaged CodeTracer: the Nix package's `ct` wrapper and the
# AppImage's AppRun each name the trace-enabled nimsuggest and the Nim language
# server they ship, and that server traces a static block with nothing else on
# PATH. Needs nix, patchelf, lddtree and python3 (all in the default dev shell).
test-packaged-nim-tracing:
  bash ci/test/packaged-nim-tracing.sh --nix
  bash ci/test/packaged-nim-tracing.sh --appimage

# CTC-3a's negative control: the conformance-vector walker the
# `ct-test-certificates` lane built (or `walker`) passes at the committed pin
# and fails at an earlier revision of the standard and at one the sibling
# lacks. Run `just test-ct-test-certificates` first, or name a walker binary.
test-certificate-vectors-wrong-pin walker="":
  bash ci/test/certificate-vectors-wrong-pin.sh {{quote(walker)}}

# GUI ViewModel suites that spawn a real backend process (`headless_session` /
# `stdio_backend`).  `test-vm-native` and `test-vm-js` both exclude them; until
# this recipe existed those exclusions pointed at nothing, so three of the four
# files ran nowhere at all.
test-vm-gui-headless: vm-test-prereqs
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-vm-gui-headless.log) 2>&1
  bash ci/lib/run-nim-test-lane.sh vm-gui-headless

# `src/ct/online_sharing/online_sharing_test.nim` performs a live
# upload/download/delete round-trip against the production sharing service, so
# it must never RUN in CI.  It is still compiled, because "never run" is how it
# rotted: at the time this lane was written it did not compile at all
# (`findTraceForArgs` matched no current signature, and `extractInfoFromKey` no
# longer existed).  A compile is the weakest check that would have caught that,
# and it costs seconds.
#
# The lane is GREEN as of AS-2, which brought the call sites up to date.  That
# is the payoff of compiling something nothing runs: the three signatures it
# had rotted against were three recorded defects, and updating the file was how
# they were noticed as closed rather than merely different.
test-online-sharing-compile:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-online-sharing-compile.log) 2>&1
  bash ci/lib/run-nim-test-lane.sh online-sharing-live --compile-only

# The platform facade's two host instantiations, compiled on the backend they
# ship on — Noir-Studio.milestones.org NS2, the first half of
# `test_one_codebase_two_platforms` ("CI fails if either build breaks").
#
# THE HOLE THIS FILLS was measured, not predicted.  `host/web_browser.nim` and
# `host/desktop_electron.nim` are `{.error.}` on the C backend, so `test-vm-unit`
# cannot compile them; and no suite in `test-vm-unit-js` imports either, because
# `platform/web_platform.nim` was deliberately built to reach no browser API and
# therefore needs neither in order to be tested.  Both properties are correct on
# their own and together they left the two most platform-specific modules in the
# product compiled by NOTHING.
#
# `web_browser.nim` then landed on `dev` at ed9d6021 in a state that does not
# compile at all — a doc comment after an object constructor's closing paren,
# `Error: invalid indentation` — and the whole suite stayed green.  This lane
# fails on exactly that, by file and line.
#
# Compile-only, for the same reason `test-online-sharing-compile` is: one module
# needs a browser and the other needs Electron, so neither can run in CI.  The
# weakest check that would have caught the defect costs seconds.
#
# It does NOT yet satisfy `test_one_codebase_two_platforms` in full.  That test
# also asks that a pane added to one platform appear in the other, which needs a
# web BUNDLE — an entry point that calls `boot()` — and there is still none.
# This is the "either build breaks" half, and it is the half that was on fire.
test-host-instantiations:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-host-instantiations.log) 2>&1
  bash ci/lib/run-nim-test-lane.sh host-instantiations --compile-only

# THE RENDERER, COMPILED BY CI AT LAST — both arms.
#
# The lane note in `host-instantiations` above recorded, honestly, that nothing
# in CI compiled `renderer.nim`: the JS lane family passes `-d:nodejs`, which
# selects std/dom's dummy document instead of the page's DOM. It used to also
# fail compilation through an obsolete SVG helper; that helper's removal did
# not make the node configuration a shipped renderer. The only thing compiling
# the renderer was the product build, at package time.
#
# THAT GAP COST A WORKING RENDERER ON `dev`. Commit 333ec709 removed
# `ui/ui_imports.nim`'s blanket re-export of `electron_lib` after auditing its
# exported symbols for uses "anywhere under `ui/`" — and `src/frontend/
# ui_js.nim`, the renderer ENTRY POINT, is not under `ui/`. It read
# `inElectron` from that re-export, stopped compiling, and no suite could see
# it. Same shape as `web_browser.nim`, same week.
#
# The fix is a third backend rather than an exception: `js-browser` is `nim js`
# with no `-d:nodejs`, compile-only by construction. See `test_lane_backend` in
# ci/lib/test-lane-files.sh, and `ci/test/renderer-browser-build.sh` for the
# property gate that proves the two arms are genuinely different builds.
#
# NEEDS isonim's `build/tailwind-styles.json`: `ui_js.nim` reaches
# `isonim/dsl/tailwind`, which `staticRead`s it at compile time, and a missing
# file is an uncatchable Nim error minutes in. `just vm-test-prereqs` generates
# it (it runs `scripts/build-tailwind.sh`; there is no `build-tailwind`
# recipe); CI seeds a `{}` placeholder in
# `.github/actions/setup-isonim-siblings`.
test-renderer-browser:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-renderer-browser.log) 2>&1
  bash ci/lib/run-nim-test-lane.sh renderer-electron
  bash ci/lib/run-nim-test-lane.sh renderer-web
  bash ci/test/renderer-browser-build.sh

# Renderer modules RUN, not only compiled: the `renderer-dom` lane builds its
# suites for the browser target (using the page's actual DOM bindings)
# and runs them under node over jsdom (`src/frontend/tests/jsdom-run.mjs`).
# `locals_answer_identity_test.nim` drives the web renderer's `ct/load-locals`
# senders through the real response fan-out and asserts one request per stop,
# in the stopped-in file's language, and that every answer is judged against
# the stop its own request was sent at.
# `later_session_launch_failure_test.nim` delivers a refusal tagged for a tab
# that is not on screen and asserts it reaches that tab's status bar only, and
# is painted into `#status` when that tab is shown.
# `tab_session_ids_test.nim` opens and closes tabs and asserts a new tab's
# session id is never one the window has used, and that a tab's requests name
# its replay.
#
# NEEDS the checkout's `node_modules/jsdom`, which the dev shell links from the
# Nix-built node modules on entry; the runner fails (rather than skipping) when
# it is absent. Same tailwind prerequisite as `test-renderer-browser`.
test-renderer-dom:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-renderer-dom.log) 2>&1
  bash ci/lib/run-nim-test-lane.sh renderer-dom

# Browser-target suites RUN in a real page in headless Chromium: the
# `renderer-chromium` lane compiles its suites for the browser target and
# `src/frontend/tests/chromium-run.mjs` loads each into a page, delivering the
# keys a suite asks for through Chromium's own input pipeline (Playwright's
# `keyboard.press` — trusted events, the browser's default actions and all).
# `view_vocabulary_chromium_test.nim` is PLAT-3's web arm in a real browser:
# the vocabulary's web binding rendered into a document, held to the same
# scripted expectations the terminal is held to, plus the measurements of what
# the browser's own elements do that `mappings.webMapping` is graded on.
#
# NEEDS `node_modules/playwright` and Playwright's Chromium, both from the dev
# shell (`PLAYWRIGHT_BROWSERS_PATH`); the runner fails rather than skipping.
test-renderer-chromium:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-renderer-chromium.log) 2>&1
  bash ci/lib/run-nim-test-lane.sh renderer-chromium

# The Electron MAIN process's modules RUN under node: the `main-process` lane
# builds its suites with the `server_index.js` defines (`-d:ctIndex
# -d:server`, which load `electron_vars` without Electron).
# `dap_session_routing_test.nim` drives the main process's DAP router with two
# sessions whose requests share a `seq` and asserts each answer reaches the
# session that asked.
# `dap_replay_selection_test.nim` asserts the router selects a tab's request
# onto the replay the Backend Manager answered for that tab, not by its tab id.
test-main-process:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-main-process.log) 2>&1
  bash ci/lib/run-nim-test-lane.sh main-process

# THE BUILD A DEVELOPER TYPES, which is not one of the two above.
#
# `test-renderer-browser` compiles the two SHIPPED arms. `just build-ui-js` and
# `just build-ui-js-hmr` compile a third configuration — `-d:ctInExtension` plus
# `--hotCodeReloading:on` — and nothing ran them, so `cloud` carried a renderer
# that could not be built by the HMR/dev loop or by the VS Code extension while
# every suite stayed green. Two independent faults were sitting in it:
#
#   * `ui/trace.nim(1088)` internal error: symbol has no generated name:
#     gutterTestLines — an `{.exportc.}` routine near the top of the module is
#     code-generated by `nim js` AT THE LINE IT IS WRITTEN, together with
#     everything it reaches, and it reached a `var` declared 800 lines further
#     down that had therefore not been named yet. See the note in `trace.nim`
#     just above `calcTraceWidth`, which carries a nine-line reproducer.
#   * `ui_js.nim(1791)` undeclared identifier: resolvePendingDapResponse — M49
#     added the proc to dap.nim's non-extension arm only.
#
# Neither is exotic and neither needed a running product to catch: both are
# compile errors, and this recipe takes about ten seconds. It ASSERTS THE
# ARTEFACT — size, that node parses it, and four symbols that disappear under
# the wrong configuration — rather than the recipe's exit status, and it also
# re-reads `justfile` so a red gate cannot be made green by deleting the
# defines. `ci/test/renderer-extension-build.sh` says why for each check.
test-renderer-extension-build:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-renderer-extension-build.log) 2>&1
  bash ci/test/renderer-extension-build.sh

# THE BUNDLE CARRIES THE RENDERER, THE WORKER AND THE MODULES — NS3's residual.
#
# `test-web-bundle` builds and boots the web INSTANTIATION. This assembles the
# whole deployment: the renderer (newly possible), the entry point, the browser
# wasm worker script, and the two Noir wasm modules when they are supplied.
#
# NS3 was never short of a loader. `host/web_browser.nim` has the registry, the
# transport and `newBrowserWasmHost(registry, scriptUrl)`, all tested, and says
# in its own doc comment that nothing calls them because "the worker script ...
# is not in the bundle". The gap was DELIVERY, and this is the step that closes
# it.
#
# The two modules are ~16 MB and ~4.6 MB and are not in the repo. Set
# CT_NOIR_WASM_COMPILER and CT_NOIR_WASM_TRACER to include them; without them
# the gate SKIPS those two loudly, prints the deployment consequence the
# manifest declares for each, and still checks everything else.
test-web-bundle-assets:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-web-bundle-assets.log) 2>&1
  bash ci/test/web-bundle-assets.sh

# THE FRONT DOOR'S LOGIC, LOCALLY — WD4.
#
# `local-development-parity.md` §4 splits this deliberately: local proves the
# middleware LOGIC, only a real edge proves the CACHE, and shipping on a green
# local run for the cache property is the specific mistake that section exists
# to prevent. So this recipe proves the fork, the allow-list and the headers
# under the real pinned wrangler; the cache-isolation gate is on the deploy.
#
# Needs the `.#ci` shell for wrangler. No stack, no network.
test-web-front-door-local:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-web-front-door-local.log) 2>&1
  bash ci/test/web-front-door-local.sh

# THE `-d:ctWeb` PARTITION MAY SHRINK AND MUST NOT GROW.
#
# §7.5 of `UI-Bundle-And-Endpoints.md` wants one bundle across all three
# deployments and says the item is most likely to be deferred; it was deferred
# on 2026-10-01 with the measurement attached. This is the deferral's boundary:
# a fifteenth compile-time fork has to be added to an inventory somebody reads,
# rather than appearing because a define was the quickest way past a problem.
# Costs milliseconds.
test-ctweb-partition-inventory:
  #!/usr/bin/env bash
  set -euo pipefail
  bash ci/test/ctweb-partition-inventory.sh

# THE PAGE PAINTS — the assertion whose absence let a blank product reach
# production with every check green.
#
# `test-web-bundle-assets` above proves the bundle CARRIES the renderer.  That
# is not the same claim as the renderer RUNNING, and the difference was a week
# of `ide.codetracer.com` serving a boot diagnostic and an empty `#dom-root`.
# This loads the assembled bundle in a real headless browser and asserts the
# DOM: the renderer's own `.welcome-screen-root`, its start options, its
# panels, and zero uncaught page errors.
#
# It runs three mutation arms beside the control, each verified to redden the
# assertion written for it — including the exact defect that shipped (publish
# the bundle without the third-party bundle and the renderer dies on
# `ReferenceError: monaco is not defined`).
#
# Reuses an assembled bundle when CT_WEB_BUNDLE_DIR is set; assembles one
# otherwise.
# THE KNOWN-FAILURE LEDGER FAILS IN BOTH DIRECTIONS.
#
# `ci/lib/known-test-failures.tsv` lets a lane stay green over a red that has
# been triaged and registered. A mechanism that can only ever suppress is
# indistinguishable from one that suppresses everything, so this drives
# `ci/lib/known_failures.py` over fixtures and asserts the exit code in each
# direction: a registered red is excused, a registered test that has started
# PASSING reddens the lane by name, and a registered test failing for an
# UNREGISTERED reason is not absorbed.
#
# That last arm is the trap this closes: an entry keyed on a test's identity
# alone swallows any failure of that test, which is how a sibling repo's ledger
# went on green-lighting a journey that had started throwing on its first line.
#
# Pure shell and python, no build: seconds, not minutes.
test-known-failures:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-known-failures.log) 2>&1
  bash ci/test/known-failures-gate.sh

test-web-renderer-mounts:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-web-renderer-mounts.log) 2>&1
  bash ci/test/web-renderer-mounts.sh

# A CLICK ON A LOW LEVEL CODE ROW, ON THE RENDER ARM THE BUNDLE SHIPS.
#
# `isonim_low_level_code_view.nim` has TWO row renderers.  The headless suites
# drive `renderInstructionRowMock`, which binds `onclick = handler`; the web
# bundle renders `renderInstructionRowWeb`, which binds through
# `isonim_dom.addEventListener`.  A suite that only exercises the Mock arm can
# be entirely green against a binding no user ever touches, which is the
# divergent-arms hazard this repo has already shipped once.
#
# `ci/test/low_level_code_row_click_probe.mjs` closes that gap in real
# Chromium: it clicks the row's CENTRE through a real hit test and asserts what
# the click asked the backend for — the command, the path, and the LINE, which
# is chosen so a payload of 43 can only come from the row actually clicked (row
# 1 is line 42 and the active row is a third offset).
#
# WHY THIS RECIPE EXISTS AND WHY IT DEPENDS ON THE STORYBOOK BUNDLE. The probe
# was named in a comment in `ci/test/web-bundle-assets.sh` — present tense,
# about a probe nothing ran — and recorded dark in
# `ci/test/shell-gate-coverage.known-dark.txt` for exactly that reason. It was
# never BLOCKED: it needs `storybook/dist/components.js` and a Playwright
# Chromium, both of which this repo's dev shell already has, and it needed the
# two lines nobody had written.  `build-storybook-components` is its only
# precondition, so it is a dependency rather than a sentence in a comment.
#
# NO SKIP ARMS, DELIBERATELY. Every input is built from source in the same
# invocation; there is no optional asset whose absence could make an assertion
# unmeasurable, so all ten checks are load-bearing on every run. The probe's own
# staleness gate refuses a `components.js` built from different source (it
# compares the command string `low_level_code_vm.nim` currently sends against
# the bundle's bytes) and exits 2 rather than reporting on a tree nobody edited.
#
# Seconds, not minutes: the `nim js` is ~2s warm and the browser leg ~5s.
test-low-level-code-row-click: build-storybook-components
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-low-level-code-row-click.log) 2>&1
  node ci/test/low_level_code_row_click_probe.mjs

# ONE LAYOUT PER MODE, AND IT SURVIVES A RELOAD.
#
# `ci/test/mode_layout_probe.mjs` measures eleven legs of rendered geometry
# through a real tab — three round trips between the modes, a splitter drag
# followed by a reload, and a deliberately corrupted layout store — and writes
# a JSON report. It has no verdict of its own: it exits 0 whether it measured
# everything or timed out on its first selector, and its header says as much
# ("Reports facts. The shell counts assertions"). Until
# `ci/test/mode-layout-in-browser.sh` there was no shell, so the probe was
# named in two comments and recorded dark among the three gates nothing
# referenced.
#
# WHAT IT ASSERTS THAT `mode_layout_test.nim` CANNOT. That test exercises the
# layout MODEL, and every assertion in it can hold of a product whose workspace
# looks wrong: a layout config is not a workspace. Nothing in this gate reads a
# config — every check is over a `getBoundingClientRect()` or over the tab
# strip the panes are actually in, because a pane exiled at zero width
# satisfies a presence check exactly as a working one does.
#
# The already-open source must survive every transition, even without replay
# tools. Supplied-report tests first check that missing tabs or unpainted
# editors fail the gate; the browser then measures the real workspace.
#
# Reuses an assembled bundle when CT_WEB_BUNDLE_DIR is set; assembles one
# otherwise (~80s), then ~20s in the browser.
test-mode-layout-in-browser:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-mode-layout-in-browser.log) 2>&1
  python3 ci/test/mode-layout-in-browser-test.py
  bash ci/test/mode-layout-in-browser.sh

# A TEST ROW OFFERS TWO ACTIONS AND ONLY ONE OF THEM RE-RUNS.
#
# The TESTS pane's per-row `⟳` and `⏵`, driven in a real browser. The
# assertion that carries the feature is not "the pane has buttons" — that
# cannot fail for its own reason — but that the three gestures move the
# recording's identity DIFFERENTLY: `⟳` changes it and does not navigate, `⏵`
# leaves it alone and opens a debugger, `⇧⏵` changes it and opens one. A
# harness that could not tell the middle case from the other two would certify
# the re-run-every-time implementation the user explicitly ruled out.
#
# Two witnesses per gesture, produced by different code at different moments:
# the recording's id, and the moment it was recorded. Both are published on
# the row (`data-ct-recording-id`, `data-ct-recorded-at`) and on the host's own
# log lines, so an id that is stable for the wrong reason — minted from the
# selector, say — is caught by the clock rather than certified.
#
# It also hit-tests the controls, which is how it found them being covered
# after a run by the BUILD overlay's click-to-dismiss backdrop.
#
# Assembles a bundle when CT_WEB_BUNDLE_DIR is unset.
test-tests-pane-row-controls:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-tests-pane-row-controls.log) 2>&1
  bash ci/test/tests-pane-row-controls.sh

# ONE PRESS RUNS ONE OPERATION, AND ONE PANE ID NAMES ONE NODE.
#
# The pane half is a fixed bug with a mutation proof: `ui/layout.nim`'s
# standalone auto-hide registration had its `continue` one level too deep, so a
# layout that already gave GoldenLayout a container for the pane fell through
# and built a SECOND div with the same id — measured as two
# `#errorsComponent-0` nodes, the GL one holding the mounted panel and an empty
# duplicate parked offscreen at x = -9999.
#
# The key half holds PLAT-68's one key router to its promise on the shipped
# bundle: every press runs exactly one operation (the router's own trace), the
# same one with the caret in Monaco and outside it, and no action runs twice —
# the three registries it replaced (Mousetrap's table, hard binds, Monaco's
# `commands`) ran one key as two actions by focus and delivered some chords
# twice.
#
# Reuses an assembled bundle when CT_WEB_BUNDLE_DIR is set; assembles one
# otherwise.
test-chord-and-pane-uniqueness:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-chord-and-pane-uniqueness.log) 2>&1
  bash ci/test/chord-and-pane-uniqueness.sh

# ONE BUNDLE, ONE DEFINITION PER NAME.
#
# A JS bundle is a single script scope, so two top-level `function foo`
# declarations are not an error: the LAST one wins and every caller of the
# first silently runs the second one's body. Two separate defects in this
# repo were exactly that, and neither announced itself:
#
#   - `--hotCodeReloading` made jsgen name routines with a per-module
#     counter, so a generic's anonymous `proc()` closures collided across
#     modules and `createMemo[CapabilityRung]` ran another module's body,
#     copying an enum through a tuple's type descriptor. The editor stopped
#     mounting. See `repro.nim`.
#   - Two `{.exportc.}` procs were both named `debugRepl`, so
#     `services/debugger_service.debugRepl` was unreachable behind
#     `renderer.debugRepl` in every build. It threw nothing; it just never
#     ran.
#
# Duplicate names alone are not sufficient for a fault — if the colliding
# bodies happen to agree, the wrong one wins and nothing looks wrong. So
# this counts names rather than waiting for a symptom, and it asserts the
# count was taken: a bundle with zero matched functions, or an expected
# bundle that was never checked, is a FAILURE and not a clean tree.
#
# Needs a built tree; pass a directory to check somewhere else.
test-js-bundle-name-uniqueness *args:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-js-bundle-name-uniqueness.log) 2>&1
  bash ci/test/js-bundle-name-uniqueness.sh {{args}}

# A SUBMENU YOU CAN CLICK, A BAR THAT DOES NOT FLICKER, AND ONE MENU ON RIGHT-CLICK.
#
# Three defects reported by one user against the deployed `ide.codetracer.com`
# on 2026-09-02, none of which any existing check could have caught, because
# every one of them is invisible to a markup or model assertion.
#
# The submenus were IN THE DOM, with the right rows, at the right coordinates —
# and clipped out of existence by the `overflow: hidden` that `dropdown-surface()`
# carried onto `#menu-main` at 09bc09b7.  Measured on the deployed revision:
# `#menu-main` at x = 10..180, `#menu-nested-elements-1` at x = 181..356 with
# nine rows, `elementFromPoint` at the centre of the first returning
# `section.lm_tabs`.  The same mixin's reveal animation replayed from
# `opacity: 0` on every rebuild of the shell — ten reveals across five pointer
# transitions — which is the flicker, and `opacity: 0` is literally the reported
# "briefly displaying the content below it".
#
# So this gate refuses to assert presence or markup.  Its subjects are a HIT
# TEST (`elementFromPoint` at the row's own painted centre, walked UP to the
# submenu, because `contains()` passes vacuously on `document.body`) and an
# OPACITY SAMPLE taken every animation frame, because a screenshot before and
# after the sweep shows a perfectly good menu both times and the flicker lives
# between the frames.
#
# The context-menu half asserts `defaultPrevented` read by a document-level
# bubble listener.  The native menu is browser chrome, outside the document, and
# is suppressed under automation in every engine, so it cannot be counted — this
# is the observable that decides whether it is drawn, and the gate says so
# rather than pretending to count two menus.
#
# It also carries a STANDING check on the mixin's precondition, asked of every
# dropdown surface on screen rather than of the one that was reported: does any
# of them clip an absolutely-positioned child?  That question cannot be asked of
# the stylesheet — a static pass over the compiled CSS reports zero escaping
# children even for `#menu-main`, because `.menu-nested-elements` is a sibling
# RULE and a child only in the DOM.
#
# Counted assertions with the count asserted, and five mutation arms each
# verified to redden exactly its own check and nothing else.  Builds its own
# `ui.js` and stylesheet into a copy of the bundle: a gate that measured a
# pre-assembled tree would be reporting on code nobody edited.
#
# Reuses an assembled bundle when CT_WEB_BUNDLE_DIR is set; assembles one
# otherwise.
test-menu-and-context-menu:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-menu-and-context-menu.log) 2>&1
  bash ci/test/menu-and-context-menu-in-browser.sh

# Soft word wrap in the browser build (codetracer-pm GUI/Editor-Word-Wrap.md):
# the configured default, Alt+Z, View > Word Wrap and its checkmark, the
# palette's View: Toggle Word Wrap, and a reload that forgets the toggle, in a
# real tab. Builds its own `ui.js` (`-d:ctWeb`) into a copy of the bundle, like
# the menu gate above; reuses CT_WEB_BUNDLE_DIR when it is set.
test-word-wrap-in-browser:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-word-wrap-in-browser.log) 2>&1
  bash ci/test/word-wrap-in-browser.sh

# THE EDITOR'S CONTEXT MENU IS THE MODE'S — the CONTENT, entry by entry.
#
# Beside the recipe above deliberately, and reading the same assembled bundle.
# That gate asserts exactly ONE menu appears on a right-click and that its hint
# row is inert; every one of its checks passes on a menu whose entire content is
# replay commands offered in Edit mode, because it never reads an entry name.
# This one names each entry and says present or absent, per mode.
#
# Reuses an assembled bundle when CT_WEB_BUNDLE_DIR is set; assembles one
# otherwise.
test-editor-context-menu-modes:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-editor-context-menu-modes.log) 2>&1
  bash ci/test/editor-context-menu-modes.sh

# THE EDITOR FOLLOWS ITS PANE WHEN THE PANE IS RESIZED — both modes, both
# directions, across two entries into Debug mode, by dragging the divider with
# the mouse.
#
# The third gate over the same re-host as the two above, and it exists because
# neither of them can see this failure: one reads the font option, the other
# reads menu entries, and both pass on an editor frozen at the size debug mode
# left it. Reported against noirstudio.dev as "resizing the panel that holds the
# Monaco editor doesn't seem to resize the actual editor, the scrollbar stays in
# place, this is in debug mode".
#
# THE CHECK THAT CANNOT PASS WHILE THE DEFECT IS PRESENT is that Monaco's
# CONTAINER — `getContainerDomNode()`, the one element `automaticLayout`'s
# ResizeObserver watches and the only one it will ever watch — is still in the
# document. The geometry checks alone are not enough, and this gate has the
# measurement to prove it: on the pre-fix tree the two `debug/shrink` legs
# returned the pane to the width the editor was frozen at, so "the editor fills
# its pane" and "layoutInfo matches" both went GREEN on a completely broken
# product. The container reading went red in all four debug legs.
#
# It also keeps the 5x5 covered: Monaco clamps a zero measurement with
# `Math.max(5, ...)`, and a 5x5 editor inside an 880x902 pane is what an earlier
# change in this area left behind. Both are asserted in the same run so neither
# can be fixed by breaking the other.
#
# Reuses an assembled bundle when CT_WEB_BUNDLE_DIR is set; assembles one
# otherwise. CT_RESIZE_GATE_TREE serves an already-built tree as-is, which is
# what the control run above was measured with.
test-editor-resize-follows-pane:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-editor-resize-follows-pane.log) 2>&1
  bash ci/test/editor-resize-follows-pane.sh

# THE SECOND BUILD — Noir-Studio.milestones.org NS2's largest unfinished item,
# which said in its own words: "no CI recipe produces a web bundle, so
# `test_one_codebase_two_platforms` is unasserted, and nothing calls the web
# instantiation's boot()".  This is that recipe, and `src/frontend/web_main.nim`
# is the entry point that calls it.
#
# Three things are checked, and the middle one is the reason the other two are
# worth anything:
#
#   1. the bundle BUILDS with `nim js`;
#   2. it links NO host bindings — zero `require(`, no `child_process`, no
#      `ipcRenderer`.  `web_main.nim` deliberately does not import
#      `platform_host`, because that module imports `host/desktop_electron` on
#      the JS backend; measured, importing and using it puts 43 `require(`
#      calls into the bundle, so this check fails on the real regression rather
#      than in principle;
#   3. it BOOTS.  Under node there is no OPFS, so the run takes §4.2's third
#      row — the in-memory volume — and the gate asserts that the session
#      announces the coming loss before editing is possible, which is the
#      product requirement rather than merely "it didn't crash".
#
# It does NOT satisfy `test_one_codebase_two_platforms` in full: that test also
# wants a pane added to one platform to appear in the other, and rendering panes
# means the renderer, which is still Electron-coupled through `platform_host`.
# This is the build half.
test-web-bundle:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-web-bundle.log) 2>&1
  bash ci/test/web-bundle-smoke.sh

# NS1's residual 1 as a ratchet: how many places in the renderer region still
# reach node or Electron directly, per module, against a checked-in budget.
#
# THE SCRIPT IS THE COUNTING RULE, which is the point of it.  The rule used to
# live in prose in the milestone file, and a looser grep over the same region
# returns nearly half again as many hits — `require("tippy.js")`,
# `require("js-yaml")` and an already-guarded `globalThis.process`, none of
# which is host access.  Someone re-deriving the number from a plausible grep
# chases modules that are already fine.  Now the rule runs, and the milestone
# file points here instead of restating it.
#
# It fails in BOTH directions: up, because a new host call in a migrated module
# is a regression; and down, because a migration whose budget was not lowered
# is work that has not been recorded and can be silently re-grown.
# NS3's loop across the worker boundary, compared BY DIGEST against the same
# loop run directly.  A Noir package held only as an in-memory path->source map
# is compiled by `noir_wasm.wasm` and traced by `noir_tracer_wasm.wasm`, twice:
# once in-process, once through `worker_threads` and the JSON protocol
# `platform/wasm_worker.nim` speaks.  The two traces must hash the same.
#
# TWO ASSERTIONS, because the digest alone is not enough and that is measured
# rather than argued: compiling without instrumentation yields a trace of ONE
# event and ZERO steps, and the digests STILL MATCH, because both paths agree
# on nothing.  So the trace is also asserted non-trivial, and the two catch
# different failures -- drop one event in the worker and the digest fails while
# the non-trivial check passes.
#
# SKIPS LOUDLY without the modules; the two .wasm files are 16 MB and 4.6 MB
# and are not in the repo.  Set CT_NOIR_WASM_COMPILER and CT_NOIR_WASM_TRACER.
test-noir-wasm-worker:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-noir-wasm-worker.log) 2>&1
  bash ci/test/noir-wasm-worker-e2e.sh

# The bundled Noir template, against the REAL toolchain -- and, when the wasm
# compiler is available, the browser's test runner against the real `nargo`.
#
# HAD NO RECIPE AND NO WORKFLOW until now, despite six production comments
# citing it as the gate that keeps the template honest -- a citation of a check
# nobody runs reads, in review, exactly like a check.
#
# Needs `nargo` and `nim` on PATH (the dev shell has both). Arm V additionally
# needs CT_NOIR_WASM_COMPILER and skips loudly without it, moving the expected
# assertion count with it so a skip cannot be mistaken for a pass:
#
#   CT_NOIR_WASM_COMPILER=/tmp/noir-wasm-out/noir_wasm.wasm just test-noir-template
test-noir-template:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-noir-template.log) 2>&1
  bash ci/test/noir-template-toolchain.sh

# The `/noir/demo` template: that it is NOT the starter, that its eight tests
# pass, and that the bug it exists to demonstrate is still reachable.
#
# Arms D/T/R/F/S need only `nargo` and `nim`. Arms A and W additionally need
# the wasm modules and skip loudly without them, moving the expected assertion
# count with them so a skip cannot read as a pass:
#
#   CT_NOIR_WASM_COMPILER=/tmp/noir-wasm-out/noir_wasm.wasm \
#   CT_NOIR_WASM_TRACER=/tmp/noir-wasm-out/noir_tracer_wasm.wasm \
#     just test-noir-demo
test-noir-demo:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-noir-demo.log) 2>&1
  bash ci/test/noir-demo-template.sh

# The `/noir/demo` path as a VISITOR gets it: the page paints, Run opens a
# replay session, and the calltrace shows exactly three `one_pass` frames.
#
# Needs an assembled bundle CARRYING THE REPLAY ENGINE, or it refuses rather
# than reporting the demo broken for a reason about the bundle:
#
#   CT_REPLAY_ENGINE_DIR=browser-replay/dist/pkg \
#   CT_NOIR_WASM_COMPILER=... CT_NOIR_WASM_TRACER=... \
#     just test-noir-demo-browser
#
# Pass CT_WEB_BUNDLE_DIR to reuse a tree instead of assembling one.
test-noir-demo-browser:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-noir-demo-browser.log) 2>&1
  bash ci/test/noir-demo-in-browser.sh

# A wasm-worker SESSION, alive in a real tab over the assembled publish tree.
#
# The e2e above drives the node twin and the twin is one-shot: it proves the
# compile/trace path and says nothing about a job that stays alive. This gate
# is the other half -- a session that opens, refuses a transaction against a
# contract it does not know, ACCEPTS the same transaction after a separate
# round trip registered it, and is then closed with the worker still running.
#
# 48 counted assertions with the count itself asserted, a control arm, a
# backpressure variant, an instrument arm that doubles as the proof that a
# dead worker reaches its runs, and three mutation arms that each redden the
# assertion written for them.  Assembles a bundle itself when
# CT_WEB_BUNDLE_DIR is unset.
test-wasm-worker-session:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-wasm-worker-session.log) 2>&1
  bash ci/test/wasm-worker-session.sh

# Every check in the Noir Build/Run path, killed on purpose, one at a time.
#
# `test_noir_build_marshalling.nim`, `test_noir_build_producer.nim` and
# `test_wasm_worker.nim` are green.  Green over what?  Each arm below breaks
# ONE line of the product and requires a NAMED test case to go red -- not "the
# suite failed", a specific case by title, so a break caught only by some other
# check is reported as a MISS.
#
# It also guards the trap the last campaign hit: an arm whose PREMISE has moved
# patches nothing, the suite passes, and the arm reports "could not be
# measured" forever while looking like coverage.  A no-op patch is a HARD
# FAILURE here, not a skip.
test-noir-build-mutations:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-noir-build-mutations.log) 2>&1
  bash ci/test/noir-build-mutations.sh

# A Build in a real browser that fetches the compiler, compiles, and PAINTS its
# result -- against the assembled publish tree.
#
# The state this replaces was green everywhere and had never fetched either
# wasm module: instrumenting `Worker.postMessage` before page scripts ran and
# exercising every Build-shaped gesture produced one `configure` message, ZERO
# `start` messages and ZERO `.wasm` requests.  So this gate's subject is the
# GESTURE, and its numbers are those three.
#
# Needs the two modules.  Assemble a bundle with CT_NOIR_WASM_COMPILER /
# CT_NOIR_WASM_TRACER / CT_NOIR_WASM_REF set and point CT_WEB_BUNDLE_DIR at it,
# or let this recipe assemble one from the same variables.  Without a compiler
# in the tree it EXITS 2 rather than passing: a gate with nothing to reach
# measures nothing.
test-noir-build-in-browser:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-noir-build-in-browser.log) 2>&1
  bash ci/test/noir-build-in-browser.sh

# EDIT, RUN, STEP, RETURN — AND THE EDIT IS STILL THERE.
#
# The Run/step half has been assertable for a while; the two ends only became
# so when edit persistence landed, because until then "comes back with the
# project as it was" was satisfied by nothing being changeable. This recipe
# exists because the script did not have one: `ci/test/noir-replay-in-browser.sh`
# and `ci/test/noir-edit-persists.sh` were both reachable only by typing their
# paths, which is the same coverage shape as a gate that never runs.
#
# Needs the two Noir modules, like `test-noir-build-in-browser`: set
# CT_NOIR_WASM_COMPILER / CT_NOIR_WASM_TRACER, or CT_WEB_BUNDLE_DIR at a tree
# that already has them. It EXITS 2 rather than passing when they are absent.
# A typed watch expression, in a real browser, showing a correct value --
# and an unanswerable one showing a stated reason.
#
# The State pane's headless suites drive the MockRenderer, and the tab strip
# that makes the Watches tab reachable existed only there: `stWatches` could
# be selected from `vm.selectTab` and from no gesture in any shipping
# product. So this gate clicks the product's own tab button and types into
# its own input, and its first mutation arm removes the strip to show the
# assertion fails against the panel that shipped.
#
# Needs Chromium and stylus from the dev shell; it EXITS 2 rather than
# passing when either is absent. Pass a path to write a screenshot.
test-watch-expressions-in-browser *args:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-watch-expressions-in-browser.log) 2>&1
  bash ci/test/watch-expressions-in-browser.sh {{args}}

# A recorded value reaches the State pane and is shown as the value it is.
#
# The sibling of `test-watch-expressions-in-browser`, over the same captured
# `ct/load-locals` body and with the same three dependencies. Where that gate
# asks whether the pane's tabs and inputs are REACHABLE, this one asks what
# the pane SAYS a value is, and whether it ever asked for one.
#
# Needs Chromium and stylus from the dev shell; it EXITS 2 rather than
# passing when either is absent. Pass a path to write a screenshot.
test-state-values-in-browser *args:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-state-values-in-browser.log) 2>&1
  bash ci/test/state-values-in-browser.sh {{args}}

# Every Call Trace row is exactly its row box, 1.5625em, at every zoom --
# including the rows that show a return value.
#
# A row with a return value used to lay out ~0.8 px taller than the others
# (two typefaces on one baseline-aligned line), so the pane's row advance was
# not its row box and drifted with the data (codetracer-pm issue
# 2026-10-18-electron-calltrace-row-advance-exceeds-its-own-row-box.md). This
# mounts the real view under the real stylesheet and the real fonts, measures
# every row at 16/20/13/12 px roots, and its mutation arms strip the fix to
# show the assertion reddens for exactly those rows.
#
# Needs nim, Chromium and stylus from the dev shell; it EXITS 2 rather than
# passing when any is absent. Pass a path to write a screenshot.
test-calltrace-row-box-in-browser *args:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-calltrace-row-box-in-browser.log) 2>&1
  bash ci/test/calltrace-row-box-in-browser.sh {{args}}

# The desktop's shared editor opens 100,000 lines within 1 s, timed in a real
# page in Chromium. This is the perf lane for that budget. A page has no CPU
# clock, so the check is wall-clock, and the lane waits for a quiet CPU: it
# measures only while the 1-minute load average is at or below the core
# count. It reports NOT MEASURED, which fails, only at its deadline
# (CT_OPEN_PERF_DEADLINE_S, default 3600 s). The gating Chromium suite
# asserts the same open's work, counted. Needs nim, node and Chromium from the
# dev shell; it EXITS 2 rather than passing when one is absent.
test-shared-editor-open-perf:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-shared-editor-open-perf.log) 2>&1
  bash ci/test/shared-editor-open-perf.sh

test-noir-replay-in-browser:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-noir-replay-in-browser.log) 2>&1
  bash ci/test/noir-replay-in-browser.sh

# EDIT -> RUN -> REPLAY -> STOP -> EDIT, three times, and the MODE is the
# subject rather than the two modes.
#
# `test-noir-replay-in-browser` above drives the same journey and is not this:
# its whole forward-direction evidence is that `#next-image` exists, and its
# verdict string smuggles the mode claim into a parenthetical over that one
# boolean. Nothing there records what the topbar was BEFORE the Run, so its
# return-leg checks are graded against an unrecorded baseline — a product that
# never entered Debug mode satisfies "no debugger pane is still mounted"
# trivially. This gate reads the surface the product itself declares
# (`data-topbar-surface`) at every leg, through one reader.
#
# It also presses the control a user can SEE. `renderer.stopAction` was
# `discard` and no Stop button existed, so the return leg was reachable only by
# `ctrl+f5` — which is what the sibling gate drives, and why the defect
# survived it.
#
# Three round trips because `Mode-Transitions.md` §6 asks for at least three:
# "the failure mode is a slot that is right once and empty afterwards".
#
# Needs the two Noir modules AND the replay engine: set CT_NOIR_WASM_COMPILER /
# CT_NOIR_WASM_TRACER / CT_NOIR_WASM_REF / CT_REPLAY_ENGINE_DIR, or
# CT_WEB_BUNDLE_DIR at a tree that already has them. It EXITS 2 rather than
# passing when they are absent.
test-noir-mode-roundtrip:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-noir-mode-roundtrip.log) 2>&1
  bash ci/test/noir-mode-roundtrip.sh

# The studio keeps what you type, across a reload that destroys every JS value.
#
# The persistence half on its own: 16 counted assertions with three reddening
# arms. `test-noir-replay-in-browser` is what asserts the same edit survives the
# Run/return round trip; this is what asserts it survives the browser.
test-noir-edit-persists:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-noir-edit-persists.log) 2>&1
  bash ci/test/noir-edit-persists.sh

# A failed build, a keystroke, and a caret that lands on the error. In a real
# browser tab, against the assembled publish tree.
#
# `test-noir-build-in-browser` ends where this begins: it proves a Build
# reaches the compiler and paints a verdict, and says nothing about what
# happens next.  What happened next was nothing at all.  `aGotoNextError` and
# `aGotoPreviousError` were live `ClientAction` members with commented-out menu
# entries and `nil` handlers; `renderer.jumpLocation` had zero callers; the
# PROBLEMS pane's row click dispatched `ct/jump-location`, a command with no
# engine implementation anywhere in the repo; and the BUILD pane's rows carried
# a `build-clickable` class, a `cursor: pointer` and a documented
# `click->jumpToLocation` whose handler was deleted in commit 20e24939.  All of
# it green.
#
# So this gate's subject is WHERE THE CARET ENDS UP, read out of Monaco with
# `getPosition()`, compared against the line and column the PROBLEMS pane
# itself paints — not against a hardcoded constant that would have to be
# "fixed" to whatever the code does.  Rows are hit-tested at their own left
# edge: the first run found the pane parked at x = -9999 inside a dismissed
# auto-hide overlay with perfectly correct diagnostics in it.
#
# Needs the two wasm modules, exactly as the recipe above does, and EXITS 2
# without them rather than passing.
test-build-error-navigation:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-build-error-navigation.log) 2>&1
  bash ci/test/build-error-navigation-in-browser.sh

# A call-trace jump puts its target line on screen, and a click in the file
# tree opens its file — both in DEBUG mode, both with a clean console.
#
# The gestures all work in Edit mode and failed after a Run, because entering
# Debug mode rebuilds the layout and left `EditorViewComponent.layoutItem`
# pointing at an item the new tree does not contain; `showTab` then activated
# through that cached `.parent` and threw `componentItem is not a child of this
# stack` inside an async proc, where it surfaced only as an unhandled
# rejection.  Measured on the pre-fix tree: 0/8 jumps followed, with the active
# editor's Monaco node DISCONNECTED — while its caret sat on the target line,
# which is why the console and the pane's height are both part of the verdict.
#
# Needs the replay engine AND the Noir modules: set CT_REPLAY_ENGINE_DIR (or
# CT_REPLAY_ENGINE_GLUE / CT_REPLAY_ENGINE_WASM) and CT_NOIR_WASM_COMPILER /
# CT_NOIR_WASM_TRACER, or CT_WEB_BUNDLE_DIR at a tree that already carries
# them.  Without a session there is no Debug mode and the gate refuses rather
# than passing over an empty list.
test-jump-follow:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-jump-follow.log) 2>&1
  bash ci/test/jump-follow-in-browser.sh

# Every check in the build-error navigation gate, killed on purpose, one at a
# time.
#
# Twenty-four green checks are worth nothing until each has been shown to go
# red for its OWN reason — a kill by some other check is reported as a MISS,
# because it means the check written for that behaviour does not cover it.  The
# five arms drop the diagnostic's column on the way to the caret, silence the
# wrap announcement, remove the chord from `default_config.yaml` (the exact
# silently-unbound failure this feature was built to avoid), stop revealing the
# pane, and stop filtering navigation to errors.
#
# Each arm asserts the patched file actually CHANGED first: a patch that
# matches nothing leaves the gate green and would report coverage forever.
#
# Slow — every arm rebuilds the renderer and drives a browser.  Point
# CT_WEB_BUNDLE_DIR at an assembled tree or each arm reassembles one.
test-build-error-nav-mutations:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-build-error-nav-mutations.log) 2>&1
  bash ci/test/build-error-nav-mutations.sh

test-renderer-host-budget:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-renderer-host-budget.log) 2>&1
  bash ci/test/renderer-host-reach-budget.sh

# NS2's SECOND half — "a pane added to one platform appears in the other".
#
# The first half ("CI fails if either build breaks") has been covered since
# `test-host-instantiations` and `test-web-bundle`.  This is the other one, and
# it was unassertable until the renderer built for a browser: you cannot compare
# two pane sets with only one bundle.
#
# `renderer-browser-build.sh` already checks the NEGATIVE half — that
# `panel_transfer` and `agentic_worktree_test_hooks` are absent from the web
# bundle, by name.  Nothing checked the panes that are supposed to be on BOTH,
# which is what the milestone actually claims.
#
# The registry is `makeComponent`'s arms, read from `src/frontend/utils.nim`;
# presence is measured in the two BUILT bundles, because a pane whose arm exists
# but whose module left the web import graph is exactly the failure this is for;
# and the kinds are a checked-in budget that fails in both directions.  Three
# independent sources, so no assertion compares a list against itself.
test-renderer-pane-parity:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-renderer-pane-parity.log) 2>&1
  bash ci/test/renderer-pane-parity.sh

# ID1's identity layer: the mutation proof, the WebCrypto seam executed under
# Node, and the assertion that no environment variable can turn verification
# off.
#
# The unit suites themselves run in `vm-unit` and `vm-unit-js` by the directory
# glob — and `identity-suites-are-in-a-lane.sh` is what makes that sentence
# checkable rather than assumed. Two identity suites were once written in a
# directory no lane globs and ran only by hand for a week; the gate finds suites
# by the identity module they IMPORT, so one written anywhere is found. M17 needs BOTH backends — it
# asserts green on C and red on JS — so do not set CT_IDENTITY_ARMS here.
test-identity:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-identity.log) 2>&1
  bash ci/test/identity-suites-are-in-a-lane.sh
  bash ci/test/identity-no-escape-hatch.sh
  bash ci/test/identity-desktop-no-credential.sh
  bash ci/test/identity-desktop-no-credential-test.sh
  bash ci/test/identity-webcrypto.sh
  bash ci/test/identity-token-mutation.sh

# WD3's verification, and the only thing in this repo that has ever watched a
# RUNNING issuer accept a token the identity layer verified.
#
# Two real processes against one local Zitadel: the probe
# (`ci/test/identity_live_device_grant_probe.nim` — the product's own modules,
# native backend, real TLS) performs RFC 8628's device flow, and a real
# headless Chromium (`ci/test/identity-device-approve.mjs`) signs in on the
# issuer's own hosted login and presses Allow.  The password is typed into a
# browser the CLI has no handle on; the two meet only at the issuer, which is
# the property the device flow exists for.  Asserted at the end: the probe
# exited 0, printed PASSED, and printed a non-empty SUBJECT — three separate
# checks, because a probe that died before finishing is not a probe that passed.
#
# NOT part of `test-identity`, on purpose.  This needs a running stack that
# nothing provisions, so it SKIPS with exit 2 and a named remedy when the stack,
# the dev CA, the registered client, Chromium or Playwright is absent — and
# `test-identity`'s `set -e` would turn every such honest skip into a red
# aggregate.  Its negative controls are `CT_IDENTITY_CLIENT_ID=<unregistered>`
# (red at the device-authorization step) and `CT_DEVICE_ACTION=deny|none` (red
# at the poll step, and `none` is bounded by CT_DEVICE_GRANT_TIMEOUT rather than
# left to hang).
test-identity-live-device-grant:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-identity-live-device-grant.log) 2>&1
  bash ci/test/identity-live-device-grant.sh

# The live probe above, COMPILE-CHECKED ONLY — same arrangement, and same
# argument, as `test-online-sharing-compile`.  It cannot run here: it needs an
# issuer and a second agent at a browser.  But it is the only caller of
# `oidc.nim`'s `awaitDeviceGrant` / `fetchJwks` pair outside a fake transport,
# so a signature change in the identity layer breaks it and breaks nothing else
# — which is precisely how `online_sharing_test.nim` came to be found rotted
# against three signatures at once.  It is also not test-shaped, so
# `test-lane-coverage.sh` would never have asked for a lane for it.
# Plugins' TLS connections (PLAT-8): a real TLS server, certificates minted per
# run, a plugin connecting through `connectTcp(tls = true)`; the chain AND the
# name are checked. The Agent Harbor source likewise, against a server whose
# certificate names another host. Needs `openssl`, `python3` and `unshare`.
test-plugin-tls:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-plugin-tls.log) 2>&1
  bash ci/lib/run-nim-test-lane.sh plugin-tls

# The WebAssembly plugin host (Extensibility-Model §11.9): the engine layer
# (src/plugin-host/engine, Rust) as a static library and `ct-plugin-host`
# linked against it, into build/bin. `engine` is wasmi (what ships; see
# Extensibility-Model §11.9.1) or wasmtime.
build-plugin-host engine="wasmi":
  bash src/plugin-host/build.sh --engine {{engine}} --out build/bin

# The WASM host's real-stack suite and ct-lens.watch run from its .wasm
# (both build their modules with src/plugin_sdk/build-wasm-plugin.sh).
test-plugin-host-wasm: build-plugin-host
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-plugin-host-wasm.log) 2>&1
  export CT_PLUGIN_HOST_BIN="$PWD/build/bin/ct-plugin-host"
  nim c -r --hints:off --warnings:off --mm:orc --path:src/frontend/viewmodel \
    --nimcache:build/nimcache/test_plugin_host_wasm -o:build/bin/test_plugin_host_wasm \
    src/frontend/viewmodel/tests/unit/test_plugin_host_wasm.nim
  nim c -r --hints:off --warnings:off --mm:orc -d:ctLensWasm --path:src/frontend/viewmodel \
    --nimcache:build/nimcache/test_ct_lens_wasm -o:build/bin/test_ct_lens_wasm \
    src/frontend/viewmodel/tests/unit/test_ct_lens_plugins.nim

test-identity-device-grant-compile:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-identity-device-grant-compile.log) 2>&1
  bash ci/lib/run-nim-test-lane.sh identity-device-grant-live --compile-only

# The live Extensions Marketplace E2E suite, COMPILE-CHECKED ONLY, as
# test-online-sharing-compile and test-identity-device-grant-compile do for the
# other two live lanes. Run, it spawns a local IsoNim marketplace binary;
# compiled, it is the only test suite that uses the native extensions client,
# SessionPlugins and ExtensionsPageVM together. Its lane is runner-owned, and
# this is the recipe that runs it (ci/test/recipe-owned-lanes-test.sh refuses a
# lane nothing runs).
test-extensions-marketplace-compile:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-extensions-marketplace-compile.log) 2>&1
  bash ci/lib/run-nim-test-lane.sh extensions-marketplace-live --compile-only

# NS7a's first verification: the development loop has no network surface, so
# there is no request for a token to ride on. Runs the gate through its own
# build path FIRST (no bundle variables set, so it compiles both arms exactly
# as CI would), then hands those artifacts to the mutation proof rather than
# rebuilding them twelve times.
test-noir-studio-signed-out:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-noir-studio-signed-out.log) 2>&1
  bash ci/test/noir-studio-signed-out.sh
  cache="$(ci/lib/nim-cache-root.sh)"
  CT_WEB_ENTRY_BUNDLE="${cache}/nsso-loop/web.js" \
  CT_RENDERER_WEB_BUNDLE="${cache}/nsso-renderer/ui.js" \
    bash ci/test/noir-studio-signed-out-test.sh

# WD7's construction half of Hosted-Session-Allocation.md §5's
# `test_noir_studio_allocates_nothing`: the Noir Studio bundle carries no
# allocation call, measured in the built bundle against a PLANTED arm that the
# same scanner sees.
#
# ITS OWN RECIPE rather than a line in the one above, because it builds the loop
# arm TWICE — once as committed and once with the allocation client imported —
# and the second build is the positive control rather than a repetition. Folding
# it in would make the recipe above's single build serve two purposes and lose
# the arm.
#
# It is NOT `test_noir_studio_allocates_nothing` itself: that assertion is the
# substrate seeing no request, which needs a running substrate to observe.
test-wd7-loop-arm-allocates-nothing:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-wd7-loop-arm-allocates-nothing.log) 2>&1
  bash ci/test/wd7-loop-arm-allocates-nothing.sh

# WD7's mutation proof for the allocation call: eight arms, each planting the
# defect that would satisfy a weaker version of one of
# `Hosted-Session-Allocation.md` §3.2's prohibitions, each naming in advance the
# `test_session_allocation.nim` case that must redden.
test-wd7-session-allocation-mutations:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-wd7-session-allocation-mutations.log) 2>&1
  python3 -u src/frontend/viewmodel/tests/unit/run-wd7-session-allocation-mutations.py

# The docs/book-isonim SSG suites.
#
# THE EXPLICIT ANSWER to "are these CI or hand-run?": CI, via this recipe, when
# the isonim-docs sibling is present — and a LOUD SKIP when it is not.  They
# were neither before: `docs/book-isonim/Justfile` has a `test` recipe that
# nothing in this repo, and nothing in any workflow, ever invoked, so ten
# suites with 63 cases sat in a state where "hand-run gate" and "never run"
# were indistinguishable.  The book cannot build without ../../../isonim-docs
# (its nimble requires it), which is why this cannot be an unconditional lane;
# saying so out loud, and failing rather than silently passing when the sibling
# is missing but CT_BOOK_ISONIM_REQUIRED=1, is what makes the answer explicit.
test-book-isonim:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-book-isonim.log) 2>&1
  echo "=== docs/book-isonim SSG suites ==="
  if [ ! -d "../isonim-docs" ]; then
    echo "MISSING-SIBLING SKIP: ../isonim-docs is not checked out."
    echo "  docs/book-isonim is built on the isonim-docs SSG framework and its"
    echo "  nimble requires ../../../isonim-docs, so neither the book nor its"
    echo "  tests can compile without it."
    if [ "${CT_BOOK_ISONIM_REQUIRED:-0}" = "1" ]; then
      echo "ERROR: CT_BOOK_ISONIM_REQUIRED=1 but the sibling is absent." >&2
      exit 1
    fi
    exit 0
  fi
  # The book's own Justfile stays the source of truth for HOW to build and run
  # the suites (`build` first, then the ten files, in that order because four
  # of them read the built public/ tree). This recipe exists to make sure
  # SOMETHING invokes it.
  #
  # The codetracer dev shell already provides a `nim` that compiles the book,
  # so the plain invocation is tried first. The `nix develop` fallback, into
  # the book's own small shell, is for a bare shell. CI is already in that
  # shell (it sets CT_BOOK_SHELL), where a second run could only repeat the
  # first one's failure.
  # The book compiles against its siblings through a generated nim.cfg, the
  # one the publish uses (ci/lib/book-isonim-nimcfg.sh says why); removed on
  # exit so the tree stays clean.
  bash ci/lib/book-isonim-nimcfg.sh "$PWD"
  trap 'rm -f docs/book-isonim/nim.cfg' EXIT
  if just --justfile docs/book-isonim/Justfile \
       --working-directory docs/book-isonim test; then
    exit 0
  fi
  if [ -n "${CT_BOOK_SHELL:-}" ]; then
    exit 1
  fi
  echo "ambient toolchain could not run the book suites; retrying in the book's own shell" >&2
  nix develop path:docs/book-isonim/shell -c just \
    --justfile docs/book-isonim/Justfile \
    --working-directory docs/book-isonim test


# ===========================================================================
# CodeTracer TUI (codetracer-specs/Front-Ends/CodeTracer-TUI.milestones.org)
# ===========================================================================
#
# The terminal front-end lives at src/frontend/tui/, IN THIS REPO, and the
# reason is a fact about the Embed SDK rather than a preference: the facade
# deliberately withholds `backend/stdio_backend` and `viewmodel/
# headless_session` — the only modules that spawn a local `replay-server` for a
# `.ct` folder — so a front-end in its own repository could not open a local
# trace through the sanctioned surface at all.  It is therefore split into
# `app/` (a declared SDK consumer) and `host/` (the one exempt directory), and
# `src/frontend/tui/main.nim` wires the two.
#
# There is deliberately NO second flake, Justfile, .nimble or AGENTS.md: this
# repo has all of them, and duplicating them was the largest wasted motion in
# the campaign's first draft.

# Everything the TUI needs before a single Nim file will link.
#
# All three were established by compiling rather than by reading, and each
# fails a long way from its cause without this recipe:
#
#   1. `isonim` vendors Facebook Yoga as a git submodule that a fresh
#      workspace does not initialise.  Absent, the first Nim file that touches
#      layout dies with `cannot find: .../yoga/yoga/YGConfig.cpp`.
#   2. Linking needs a tree-sitter grammar archive, built here from the ten
#      grammars this repo already vendors under `libs/` — `tree-sitter-nim`
#      does not ship `src/parser.c`, it is generated.
#   3. The link line carries `-ltree-sitter`, whose runtime this repo's dev
#      shell puts on neither the linker's search path nor LD_LIBRARY_PATH.
#
# IDEMPOTENT AND TIMESTAMP-GUARDED, because CI capacity is short and these
# submodules are large: git is invoked only for a submodule that is actually
# empty, and the archive is rebuilt only when a grammar source is newer than
# it.  A warm runner does no work.  Note what is NOT here: `--recursive` over
# all of `libs/`, which would fetch every vendored dependency in the repo to
# link ten grammars.
tui-prereqs:
  #!/usr/bin/env bash
  set -euo pipefail

  # 1. isonim's Yoga submodule.  Checked by the file the compiler names when it
  #    is missing, not by `dirExists`: an uninitialised submodule IS a
  #    directory, so its presence proves nothing.
  if [ -d ../isonim ]; then
    if [ ! -f ../isonim/src/isonim/layout/yoga/yoga/YGConfig.cpp ]; then
      echo "[tui-prereqs] initialising isonim's Yoga submodule"
      git -C ../isonim submodule update --init src/isonim/layout/yoga
    fi
  else
    echo "[tui-prereqs] ../isonim is not checked out; the TUI cannot build without it" >&2
    exit 1
  fi

  # 2. The grammar submodules the TUI links — exactly those, read from
  #    .gitmodules so this recipe and scripts/build-tui-grammars.sh cannot
  #    disagree about the set.
  missing=()
  while read -r path; do
    [ -n "${path}" ] || continue
    if [ ! -f "${path}/src/grammar.json" ] && [ ! -f "${path}/src/parser.c" ]; then
      missing+=("${path}")
    fi
  done < <(git config -f .gitmodules --get-regexp '^submodule\..*\.path$' |
             awk '{print $2}' | grep '^libs/tree-sitter-')
  if [ "${#missing[@]}" -gt 0 ]; then
    echo "[tui-prereqs] initialising ${#missing[@]} grammar submodule(s): ${missing[*]}"
    git submodule update --init "${missing[@]}"
  fi

  # 3. The archive, the generated parser, and the tree-sitter runtime.
  bash scripts/build-tui-grammars.sh

# Build the TUI binary.
#
# `--mm:orc -d:release` is the configuration CodeTracer-TUI.md §5.4 specifies,
# and CTUI-0 asks for it to be VERIFIED rather than assumed — the first draft's
# risk note about ORC was written without either configuration having been run.
# The test lane compiles the same code under the default debug flags, so both
# arms of that check exist and are exercised by different recipes.
build-tui: tui-prereqs
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p build/bin test-logs
  # The linker flags resolved by tui-prereqs.  Read rather than recomputed, so
  # the binary and the test lane link against the same runtime.
  read -r -a ts_flags < <(sed 's/^/--passL:/; s/ / --passL:/g' \
    build/grammars/tui-link-flags.txt)
  # WHICH GRAMMAR ARCHIVE THE LINKER IS HANDED, said explicitly.
  #
  # `isonim_tui/syntax/treesitter_ffi.nim` emits an archive path as `{.passl.}`,
  # and its default is an absolute path inside the isonim-tui checkout — a fact
  # about that sibling's build tree rather than about this binary.  Upstream now
  # reads it from `isonimTuiGrammarArchive {.strdefine.}`, so this names OUR
  # ten-grammar archive and the sibling path is never consulted.  Without the
  # define the link silently falls back to whatever sits at the baked path,
  # which `just grammars` in isonim-tui will happily replace with a TWO-grammar
  # archive; `test_tui_build_prerequisites.nim` asserts the member count at both
  # paths so that substitution cannot pass unnoticed.
  nim c --hints:off \
    --mm:orc -d:release \
    --path:src/frontend/viewmodel \
    "-d:isonimTuiGrammarArchive=${PWD}/build/grammars/libcodetracer_tui_grammars.a" \
    "${ts_flags[@]}" \
    --nimcache:build/nimcache/codetracer-tui \
    -o:build/bin/codetracer-tui \
    src/frontend/tui/main.nim
  echo "built build/bin/codetracer-tui ($(wc -c <build/bin/codetracer-tui) bytes)"

# Tier 1: the TUI suites that need no terminal.
#
# Fast, headless, and self-referential by construction — the in-process harness
# both emits the ANSI and validates the screen it derived from that emission,
# which is exactly why `test-tui-real-terminal` below exists and why CTUI-2
# makes cross-tier equivalence the campaign's third milestone rather than its
# last.
#
# CTUI-1 put `test_fixture_corpus.nim` in this lane, and it is the one suite
# here that is NOT self-contained: it opens real recorded traces through a real
# `replay-server`, and records them from `test-programs/` on a cold cache. So
# this lane needs a built `replay-server` (anywhere
# src/common/replay_server_path.nim searches, or $REPLAY_SERVER_BIN) and,
# until `test-logs/tui-fixtures/` is warm, `ct` (beside that engine, or
# `src/build-debug-repro/bin/ct`) plus the recorders the fixtures name. Missing ones
# are reported as counted `MISSING-PREREQ SKIP:` lines and an all-skipped run
# FAILS — see that file's header. The first run on a workspace therefore costs
# a few recordings; every run after it hits the content-addressed cache.
#
# The Tier-1 suites that open an rr recording of a native program (every one
# importing `fixtures/native_recording`, PLAT-60's Low Level Code suite among
# them) are NOT here: they are the `tui-native` lane, `test-tui-native` below,
# because they need rr and `ct-native-replay`, which the hosts this lane runs
# on cannot provide.
test-tui: tui-prereqs
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-tui.log) 2>&1
  # A stalled engine's state goes to test-logs/ (uploaded with every CI run):
  # `viewmodel/backend/engine_stall_dump.nim`, written before anything tears
  # the engine down, says whether a `DapStalledError` was a hang or starvation.
  export CODETRACER_STALL_DIAGNOSTICS_DIR="${CODETRACER_STALL_DIAGNOSTICS_DIR:-$PWD/test-logs/engine-stalls}"
  # The CTF-M13 suites' Agent Harbor inputs, pinned (nix/ah-test-kit.nix);
  # a variable already set is left alone.
  source scripts/ah-test-inputs.sh
  bash ci/lib/run-nim-test-lane.sh tui

# Tier 1, the rr half: the TUI suites that open an rr recording of a native
# program (`ci/lib/test-lane-files.sh`'s `tui-native` lane — every Tier-1 suite
# importing `fixtures/native_recording`).
#
# PREREQUISITES, none of which this recipe builds: a built `replay-server`
# (`just build-once`), a working `rr` on the PATH, `ct-native-replay` at
# `../codetracer-native-backend/target/debug/` or `$CT_NATIVE_REPLAY_PATH`
# (`just ensure-ct-native-replay`, or `just test-gui`, which builds it through
# `scripts/build-siblings.sh`), and the `../codetracer-native-test-programs`
# sibling whose `c/sudoku_solver` the fixture records. A missing one is a
# counted `MISSING-PREREQ SKIP:`, and an all-skipped file fails the lane.
#
# rr works only on some hosts, so CI runs this in `test-ui-tests-rr` — the job
# the workflow routes rr work to — after its `ci/setup-rr-backend.sh` and
# `just test-gui` steps, and not in `tui-tests`, where these suites skipped
# every case (codetracer-pm
# `issues/2026-11-09-tui-job-runs-plat60-and-plat65-without-their-prerequisites.md`).
# `ci/test/native-recording-suites-run-where-rr-is-test.py` holds that order.
test-tui-native: tui-prereqs
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-tui-native.log) 2>&1
  bash ci/lib/run-nim-test-lane.sh tui-native

# Tier 2: the TUI suites that spawn the real binary in a real pty.
#
# Depends on `build-tui` because that is what the child process IS: TermAssert
# spawns `build/bin/codetracer-tui` and parses its byte stream with libvterm.
# A missing binary is reported by the suite, by name, with the recipe that
# builds it — never skipped.
test-tui-real-terminal: build-tui
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-tui-real-terminal.log) 2>&1
  # A stalled engine's state goes to test-logs/ (uploaded with every CI run):
  # `viewmodel/backend/engine_stall_dump.nim`, written before anything tears
  # the engine down, says whether a `DapStalledError` was a hang or starvation.
  export CODETRACER_STALL_DIAGNOSTICS_DIR="${CODETRACER_STALL_DIAGNOSTICS_DIR:-$PWD/test-logs/engine-stalls}"
  bash ci/lib/run-nim-test-lane.sh tui-real-terminal

# ─── Scenarios: CodeTracer's DemoVideoScript pack ────────────────────────────
#
# The user-level tests as scenarios (src/tests/scenarios/README.md): one
# scenario file runs on the desktop (Playwright), the terminal (TermAssert)
# and the GPUI window (GuiAssert). The runner and the backends are siblings
# at repro.lock's pins (ci/test/scenarios.sh names them). A failed run's
# recording is under build/scenario-runs/; `.agents/codebase-insights.txt`,
# "Scenario run recordings", says how to read one.

# The runner, the stage tool and the three flavours' programs.
scenario-build *parts:
  bash ci/test/scenarios.sh build {{parts}}

# The scenario linter over every scenario: no step may reach application code.
scenario-lint:
  bash ci/test/scenarios.sh lint

# The scenario stage tool's own suites (src/tests/scenarios/stages/*_test.nim):
# the `scenario-stages` test lane.
scenario-stage-test:
  bash ci/test/scenarios.sh stage-test

# The GPUI scenario binding's own suites (src/tests/scenarios/bindings/
# guiassert/*_test.nim, over committed window frames, through tesseract): the
# `scenario-bindings` test lane.
scenario-gui-binding-test:
  bash ci/test/scenarios.sh gui-binding-test

# The editor scenario bindings' own suites (src/tests/scenarios/bindings/
# termassert/*_test.nim, over screens Neovim and Emacs draw): the
# `scenario-term-bindings` test lane.
scenario-term-binding-test:
  bash ci/test/scenarios.sh term-binding-test

# One flavour's lane: `terminal`, `gpui` or `electron` (the last two need a
# display: run them under Xvfb, as `scenario-lane-xvfb` does).
scenario-lane flavour: build-tui
  #!/usr/bin/env bash
  set -euo pipefail
  # A stalled engine's state goes to test-logs/ (uploaded with every CI run):
  # `viewmodel/backend/engine_stall_dump.nim`, written before anything tears
  # the engine down, says whether a `DapStalledError` was a hang or starvation.
  export CODETRACER_STALL_DIAGNOSTICS_DIR="${CODETRACER_STALL_DIAGNOSTICS_DIR:-$PWD/test-logs/engine-stalls}"
  bash ci/test/scenarios.sh lane {{flavour}}

# A lane on a private Xvfb at 2560x1440, 96 dpi (the desktop's and GPUI's).
scenario-lane-xvfb flavour:
  #!/usr/bin/env bash
  set -euo pipefail
  . "{{justfile_directory()}}/scripts/lib/own-xvfb.sh"
  trap "own_xvfb_stop" EXIT
  own_xvfb_start -screen 0 2560x1440x24 -dpi 96 -nolisten tcp || exit 1
  bash ci/test/scenarios.sh lane {{flavour}}

# The inventory of the UI tests and their port, checked against the tree.
scenario-inventory:
  python3 ci/test/scenario-inventory.py

# The documentation's captures, made deterministically by the scenarios the
# pages cite (`<!-- capture scenario=… capture=… -->`); `--check` fails when a
# page's capture is not what its scenario produces now.
docs-captures *args: build-tui
  bash ci/test/docs-captures.sh {{args}}

# The persona capture tool (CodeTracer-TUI-Terminal-Adaptation.md §13.1): run
# the binary's start-up round in the terminal it runs in and save the answers
# as a persona fixture. Linked like `build-tui`, since it writes the round
# with the same `host/terminal_probe.queriesFor`.
build-capture-terminal-persona: tui-prereqs
  #!/usr/bin/env bash
  set -euo pipefail
  read -r -a ts_flags < <(sed 's/^/--passL:/; s/ / --passL:/g' \
    build/grammars/tui-link-flags.txt)
  nim c --hints:off --mm:orc -d:release \
    --path:src/frontend/viewmodel \
    "-d:isonimTuiGrammarArchive=${PWD}/build/grammars/libcodetracer_tui_grammars.a" \
    "${ts_flags[@]}" \
    --nimcache:build/nimcache/capture-terminal-persona \
    -o:build/bin/capture-terminal-persona \
    tools/capture-terminal-persona/capture_terminal_persona.nim

# Tier 3 (§13.4): the shipped binary in REAL terminal emulators — kitty,
# xterm, Ghostty and Alacritty on a private Xvfb, foot on GuiAssert's headless
# sway, tmux inside kitty — each from this checkout's pinned nixpkgs. Per
# terminal: the persona captured and compared with the committed one, the
# profile (`--capabilities=json`), the glyph test card screenshotted and read
# by OCR and pixel checks, OSC 52 accepted or refused against the profile's
# clipboard axis. An emulator this host cannot run is a counted
# `MISSING-PREREQ SKIP:`. Needs ../GuiAssert (its dev shell runs the suite).
test-tui-real-emulators: build-tui build-capture-terminal-persona
  bash ci/test/tui-real-emulators.sh

# PLAT-1: `--ui` front-end selection, end to end
# (codetracer-specs/CLI/ct/ui-selection.md).
#
# FOUR REAL ARTEFACTS, and the recipe names the two it can build. The lane
# drives `codetracer-launcher/out/launcher` -> `src/build-debug-repro/bin/ct` ->
# `build/bin/codetracer-tui` on a real recording, and separately starts a real
# `ct host` server (which spawns `node server_index.js`) twice, once by each
# spelling, and compares the served bytes.
#
# `build-tui` and `build-once` are dependencies because the suites ASSERT those
# binaries exist rather than skipping when they do not (docs/tui-testing.md
# rule 1), so a lane that did not build them would be red for a reason that is
# not a defect. The LAUNCHER is deliberately NOT built here: it lives in a
# sibling repository, PLAT-1's own first test is that this repository has not
# changed it, and a recipe that rebuilt it would be the one thing able to
# invalidate that claim. The suite names `cd ../codetracer-launcher && just
# build` when it is missing.
# PLAT-20: build the GPUI front-end component.
#
# NO GRAMMAR PREREQUISITE and no `tui-prereqs`, deliberately: this binary links
# no terminal renderer and no tree-sitter archive, which is the shell/leaf split
# being true of the BUILD rather than only of the source. It does need
# `isonim-gpui`'s Rust shim at RUN time — `isonim_gpui/bindings.nim` dlopens
# `libgpui_nim_shim.so` and falls back to a bare soname — so the recipe says so
# rather than producing a binary that dies on its first call.
#
# `--mm:orc -d:release` matches `build-tui`, for the same reason CTUI-0 gives
# there: the shipped configuration is the one that should be built by the
# build recipe, and the test lane compiles the same code under debug flags, so
# both arms exist and are exercised by different recipes.
build-gpui:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p build/bin test-logs
  shim_dir="${ISONIM_GPUI_SHIM_DIR:-$(cd .. 2>/dev/null && pwd)/isonim-gpui/rust/target/debug}"
  if [ ! -e "${shim_dir}/libgpui_nim_shim.so" ] && \
     [ ! -e "${shim_dir}/libgpui_nim_shim.dylib" ]; then
    echo "WARNING: isonim-gpui's Rust shim is not built at ${shim_dir}." >&2
    echo "  codetracer-gpui will compile, and will fail at run time when it" >&2
    echo "  dlopens the shim. Build it with:" >&2
    echo "    cd ../isonim-gpui && just rust-build" >&2
  fi
  # ONE definition of the compile flags, shared with the freshness gate.
  # `bf_gpui_nim_args` is what `ci/lib/build-freshness.sh` replays to
  # recompute the input closure, so the gate and this recipe cannot drift
  # into compiling two different programs and agreeing about it.
  source ci/lib/build-freshness.sh
  gpui_args=()
  while IFS= read -r a; do gpui_args+=("$a"); done < <(bf_gpui_nim_args)
  nim c --hints:off \
    "${gpui_args[@]}" \
    --nimcache:build/nimcache/codetracer-gpui \
    -o:build/bin/codetracer-gpui \
    src/frontend/gpui/main.nim
  echo "built build/bin/codetracer-gpui ($(wc -c <build/bin/codetracer-gpui) bytes)"
  # THE STAMP, as the build's last act. Without it the binary is unstamped,
  # and `ci/test/plat37-macos-window-capture.sh` REFUSES to capture through an
  # unstamped binary — which is how a 2026-10-07 binary came to be compared
  # against a 2026-10-12 Electron bundle, 127 commits apart, and eleven
  # findings were raised against the pair.
  bf_gpui_write_stamp "$PWD" || {
    echo "FAIL: the binary was built but could not be stamped, so no lane" >&2
    echo "  will accept it. This is deliberate: an unstamped artefact is the" >&2
    echo "  one that goes green against another week's build." >&2
    exit 1
  }

# PLAT-20: the GPUI shell's own suites — the dock projection against gpui-kit's
# committed fixtures, and the shell/leaf split through the real isonim-gpui
# shim.
#
# The two CROSS-front-end suites are in the `tui` lane, because comparing the
# two projections needs both and only that lane links `isonim_tui`. This is
# noted here rather than only in `ci/lib/test-lane-files.sh` so somebody
# running `just test-gpui-shell` to check PLAT-20 knows it is half the story.
# Pin the Agent Harbor test kit published for one agent-harbor commit
# (nix/ah-test-kit.nix): reads its published .sha256 and rewrites the pin.
# Re-run `just test-tui` and `just test-gpui-shell` before committing it.
bump-ah-test-kit commit:
  bash scripts/bump-ah-test-kit.sh {{commit}}

test-gpui-shell:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-gpui-shell.log) 2>&1
  # The CTF-M13 suites' Agent Harbor inputs, pinned (nix/ah-test-kit.nix);
  # a variable already set is left alone.
  source scripts/ah-test-inputs.sh
  bash ci/lib/run-nim-test-lane.sh gpui-shell

# The story-parity harness: every story in tools/story-parity/stories.txt drawn
# by each renderer arm (the DOM arm is CodeTracer's Electron) at the desktop
# default, small, large and HiDPI sizes, compared pixel by pixel with the DOM
# arm; `--check` holds the result to src/tests/visual/story-parity-floors.json.
# See scripts/story-parity.sh.
[positional-arguments]
story-parity *args:
  bash scripts/story-parity.sh "$@"

# The floor gate behind it (tools/story-parity/report.mjs), shown working:
# floors only fall, and --rebaseline-reference raises one only when the arm's
# capture is byte-identical to the one that set it. Needs node; no captures.
test-story-parity-report:
  bash ci/test/story-parity-report-test.sh

# The harness's DOM arm draws the same bytes every time: one story, three
# times under one ambient fontconfig and once under an opposite one, at 1x and
# 2x, every capture of a size identical. Builds the stylesheets and the
# component bundle once (or reuses STORY_PARITY_BUILD_TREE).
test-story-parity-dom-determinism:
  bash ci/test/story-parity-dom-determinism-test.sh

# When the DOM arm takes its capture (tools/story-parity/capture-dom.mjs),
# shown working in a real Electron: a page whose `load` never fires is
# captured, a story pending for a while is captured once it cleared, and one
# that never clears fails within its deadline, naming what it waited for.
# Needs the dev shell (node, Playwright, Electron, Xvfb).
test-story-parity-capture:
  bash ci/test/story-parity-capture-ready-test.sh

# The zgui front-end (`codetracer-zgui`, src/frontend/zgui/): a proof of
# concept of the debugger on zgui's retained document, through isonim-zgui.
#
# The shim is built here, from the sibling `isonim-zgui` checkout, with this
# shell's Rust and C library, so the binary and the shim it loads agree on the
# C library (a shim built in isonim-zgui's own flake links a newer glibc than
# this shell's and cannot be loaded into a binary built here). On Linux the
# libraries zgui loads at run time (Vulkan, Wayland, X11, fonts) are put on
# the shim's run path from the shell's GPUI runtime set. The binary records
# the shim's absolute path, so it runs from anywhere.
build-zgui:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p build/bin
  zgui_rust="$(cd .. && pwd)/isonim-zgui/rust"
  if [ ! -f "${zgui_rust}/Cargo.toml" ]; then
    echo "isonim-zgui is not checked out beside this repository" >&2
    echo "  (expected ${zgui_rust}); it is in the codetracer project's workspace." >&2
    exit 1
  fi
  if [ -n "${CODETRACER_GPUI_RUNTIME_LIB_PATH:-}" ]; then
    export RUSTFLAGS="${RUSTFLAGS:-} -C link-arg=-Wl,-rpath,${CODETRACER_GPUI_RUNTIME_LIB_PATH}"
  fi
  quietly="$PWD/ci/lib/build-quietly.sh"
  (cd "${zgui_rust}" && "$quietly" "the zgui shim" cargo build --release --locked)
  shim="${zgui_rust}/target/release/libzgui_nim_shim.so"
  [ -e "${shim}" ] || shim="${zgui_rust}/target/release/libzgui_nim_shim.dylib"
  "$quietly" codetracer-zgui nim c --hints:off --mm:orc -d:release --path:src/frontend/viewmodel \
    -d:zguiShimPath="${shim}" \
    --nimcache:build/nimcache/codetracer-zgui \
    -o:build/bin/codetracer-zgui \
    src/frontend/zgui/main.nim
  echo "built build/bin/codetracer-zgui ($(wc -c <build/bin/codetracer-zgui) bytes) against ${shim}"

# The sheets the zgui window installs from the build root (`--build-root`,
# `installEditorSheets`): the editor pane's (`frontend-styles`) and Monaco's
# (`frontend-public-resources`). Built by repro.nim's targets, as StoryBook's
# are (scripts/build-storybook-recipe-outputs.sh): a build root that is missing
# them, or holds a sheet compiled before its source was fixed, draws the
# editor without its decorations.
zgui-sheets:
  bash scripts/build-storybook-recipe-outputs.sh styles public

# The zgui front-end's suites (the `zgui` lane), headless on zgui's own
# platform: the binding against the web binding with no recording, and the
# built `codetracer-zgui` on the `calc` recording. On Linux zgui draws with
# Mesa's software Vulkan driver, taken from the shell's GPUI runtime set.
test-zgui: build-zgui zgui-sheets
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-zgui.log) 2>&1
  shim_dir="$(cd .. && pwd)/isonim-zgui/rust/target/release"
  export LD_LIBRARY_PATH="${shim_dir}${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"
  export DYLD_LIBRARY_PATH="${shim_dir}${DYLD_LIBRARY_PATH:+:${DYLD_LIBRARY_PATH}}"
  if [ -n "${CODETRACER_GPUI_RUNTIME_LIB_PATH:-}" ] && [ -z "${VK_ICD_FILENAMES:-}" ]; then
    IFS=: read -r -a dirs <<<"${CODETRACER_GPUI_RUNTIME_LIB_PATH}"
    for d in "${dirs[@]}"; do
      icd="${d%/lib}/share/vulkan/icd.d/lvp_icd.$(uname -m).json"
      if [ -f "${icd}" ]; then export VK_ICD_FILENAMES="${icd}"; break; fi
    done
    export ZGUI_BACKENDS=vulkan
  fi
  bash ci/lib/run-nim-test-lane.sh zgui

# The GPUI suites that open an rr recording of a native program
# (`ci/lib/test-lane-files.sh`'s `gpui-native` lane — every suite under
# `src/frontend/gpui/tests/` importing `fixtures/native_recording`, PLAT-60's
# Low Level Code pane over a C program among them). In `gpui-shell` they
# skipped every case: nothing there provides `ct-native-replay`.
#
# Builds what the lane runs: `build/bin/codetracer-gpui` (`build-gpui`, which
# needs isonim-gpui's shim built in that sibling's own shell) and
# `ct-native-replay` (`ensure-ct-native-replay`, from
# `../codetracer-native-backend`). Also needs a built `replay-server`, a
# working `rr` and the `../codetracer-native-test-programs` sibling; a missing
# one is a counted `MISSING-PREREQ SKIP:`, and an all-skipped file fails the
# lane. CI runs this in `test-ui-tests-rr` beside `test-tui-native`.
test-gpui-native: build-gpui ensure-ct-native-replay
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-gpui-native.log) 2>&1
  bash ci/lib/run-nim-test-lane.sh gpui-native

# ─── PLAT-35: cross-renderer visual alignment ───────────────────────────────
#
# "The GPUI front-end looks like the Electron one", as a check that can fail.
# THREE recipes, because the three things they do fail for different reasons
# and one must not mask another.
#
#   plat35-capture-electron   drives the REAL Electron front-end under Xvfb
#                             through the shared scenario definition, writes a
#                             PNG per named view and the eight layout answers
#                             per scenario, and asserts the tier-1 determinism
#                             canary WITHIN that renderer.
#   plat35-answer-independence  the §30a source scan: neither producer may read
#                             the other's medium, and the shared vocabulary may
#                             hold no reader at all. Carries its own positive
#                             control, so an absence grep that has stopped
#                             matching cannot pass.
#   test-plat35-visual-alignment  the GATE: §3's oracle table parsed at run
#                             time, the two-direction set equality with the
#                             cardinality on both sides, and eight questions
#                             times six scenarios compared as values.
#
# THE ORDER MATTERS AND IS NOT ENFORCED HERE ON PURPOSE. The Nim gate reads the
# Electron arm's recorded answers and FAILS BY NAME when they are absent,
# naming the capture recipe — rather than skipping, and rather than this recipe
# silently re-capturing. A gate that regenerates its own input is a gate that
# can never be stale and can never be wrong.

# Capture the Electron front-end's named views and layout answers.
# Needs a built frontend (`just build-once`) and a recorded `calc` fixture
# (`just test-tui` once).
#
# ITS OWN Xvfb, AT `-dpi 96`, AND THAT IS THE WHOLE REASON THIS RECIPE DOES NOT
# DELEGATE TO `test-gui-prebuilt`.
#
# Measured 2026-09-21. `test-gui-prebuilt` starts `Xvfb :N -screen 0
# 1920x1080x24` with no `-dpi`, the X server then reports about 100.5 dpi, and
# Chromium derives a device scale factor of 1.046875 from it. A screenshot is
# in DEVICE pixels, so a 1440x900 CSS viewport lands on disk as 1508x943 and
# the default 1837x1034 window lands as 1923x1082 — which is exactly the size
# all six committed captures had, including the three declared 1440x900.
#
# At `-dpi 96` the factor is exactly 1, the window's content size, the page's
# CSS viewport and the PNG's IHDR all carry the same two numbers, and the
# capture can assert them against the scenario's declared viewport instead of
# against nothing. The spec asserts `devicePixelRatio == 1` and names this
# recipe when it does not hold, so running the lane the other way fails rather
# than quietly writing 1.046875x images again.
#
# AND A 2560x1440 SCREEN, WHICH IS LARGER THAN THE LARGEST DECLARED VIEWPORT.
# Measured 2026-09-21, by the new assertion catching it on its first run: on a
# 1920x1080 screen a window asked for a 1920x1080 CONTENT area gets a
# 1919x1079 CSS viewport — the screen has to hold the window's frame as well as
# its content, so the widest viewport in the matrix cannot equal the widest
# screen. The three `wide` scenarios failed by name with
# `Expected "1920x1080" / Received "1919x1079"`, which is the assertion doing
# the job the declaration could not: the same three had been silently captured
# at 1923x1082 for the whole milestone.
#
# The screen is therefore sized from the matrix rather than from the host, with
# headroom. A viewport added to `scenarios.json` that does not fit here will
# fail the same way, by name, in the same place.
[positional-arguments]
plat35-capture-electron *args:
  #!/usr/bin/env bash
  set -euo pipefail
  # A capture lane measures pixels, not speed: its launches are not gated on
  # the performance limits a contended host cannot meet
  # (`lib/performance-limits.ts`, `CODETRACER_PERF_LIMIT_SCALE`).
  export CODETRACER_PERF_LIMIT_SCALE="${CODETRACER_PERF_LIMIT_SCALE:-4}"
  export CODETRACER_ELECTRON_ARGS="${CODETRACER_ELECTRON_ARGS:---no-sandbox --no-zygote --disable-gpu --disable-gpu-compositing --disable-dev-shm-usage}"
  # The editor the oracle's readings (LAW-R5, the tier-4 readings) were taken
  # on: Monaco, behind the `sharedEditor` setting since the shared editor
  # became the default. Re-measure on the shared editor before dropping this
  # (codetracer-pm issues/2026-11-23-electron-captures-pinned-to-monaco-…).
  export CODETRACER_SHARED_EDITOR="${CODETRACER_SHARED_EDITOR:-0}"
  # THE `calc` RECORDING, recorded when this host has none (a CI job that runs
  # no terminal lane first) — the spec refuses without it.
  bash scripts/record-calc-fixture.sh
  case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*|*_NT*|Darwin)
      just test-e2e tests/visual/visual-alignment-capture.spec.ts "$@"
      ;;
    *)
      # Started through the shared helper, which waits for the display to
      # answer instead of sleeping (scripts/lib/own-xvfb.sh).
      . "{{justfile_directory()}}/scripts/lib/own-xvfb.sh"
      trap "own_xvfb_stop" EXIT
      own_xvfb_start -screen 0 2560x1440x24 -dpi 96 -nolisten tcp || exit 1
      just test-e2e tests/visual/visual-alignment-capture.spec.ts "$@"
      ;;
  esac

# PLAT-45: the arrangement the REAL Electron front-end opens `calc` with on its
# first-run path — once over the committed (generated) default and once over a
# scratch build of the shared tree with one edit — written to
# src/tests/visual/answers/plat45-default-arrangement.electron.json for
# `src/frontend/tui/tests/test_plat45_three_media.nim`; and the desktop's
# remember / restart / View > Reset Layout spec
# (`tests/layout/plat45-desktop-remembers-own.spec.ts`). Both run THIS
# checkout's desktop JavaScript (`scripts/plat45-desktop-prefix.sh`). Its own
# Xvfb, as `plat35-capture-electron` does, when no display is set.
[positional-arguments]
plat45-capture-electron *args:
  bash scripts/plat45-capture-electron.sh "$@"

# PLAT-45: the GPUI window's FIRST SCREEN, on a headless sway, with no
# remembered layout — the frame `plat45-window-record` reads the arrangement
# off. Needs the windowed binary (`-d:gpuiShimPath=<windowed shim>`,
# `CODETRACER_WINDOW_BIN_PINS_SHIM=1`) and the `calc` recording.
plat45-arrangement-window:
  bash ci/test/plat45-arrangement-window.sh

# Read the window's frames through PLAT-39's pixel reader and commit the
# record `test_plat45_three_media.nim` asserts over. Needs `tesseract`.
plat45-window-record:
  #!/usr/bin/env bash
  set -euo pipefail
  nim c -r --hints:off --warnings:off --path:../GuiAssert/src \
    --path:src/frontend --path:src/frontend/viewmodel \
    --nimcache:nimcache/plat45rec -o:build/plat45_window_record \
    src/tests/visual/screen_oracle/plat45_window_record.nim

# PLAT-47 part B: the GPUI window driven by a REAL pointer device and a REAL
# key on a headless sway — a divider drag, a tab dragged over the four drop
# kinds, Esc, the VCS tab, the wheel over the call trace — framed after every
# step (`ci/test/plat47_gpui_window.py` says what each frame is). Needs the
# windowed binary (`-d:gpuiShimPath=<windowed shim>`,
# `CODETRACER_WINDOW_BIN_PINS_SHIM=1`), isonim-gpui's `build/virtual-pointer`,
# and the compositor tools of isonim-gpui's dev shell.
plat47-gpui-window:
  bash ci/test/plat47-gpui-window.sh

# Measure those frames into the committed
# `src/tests/visual/plat47-gpui-window.json` that
# `src/frontend/gpui/tests/test_plat47_gpui_window.nim` asserts over. Needs
# `tesseract`.
plat47-gpui-window-record:
  python3 ci/test/plat47_gpui_window.py record

# PLAT-48: the top bar and the auto-hide panels in a REAL GPUI window — the
# menu, the desktop's debugger marks, the omnibar, the footer and TOP strips,
# pin / unpin — driven by a virtual pointer and wtype on a headless sway and
# framed with grim (ci/test/plat48_gpui_window.py). Needs isonim-gpui's dev
# shell tools and a windowed binary (`CODETRACER_WINDOW_BIN_PINS_SHIM=1`).
plat48-gpui-window:
  bash ci/test/plat48-gpui-window.sh

# Measure the captured frames into `src/tests/visual/plat48-gpui-window.json`,
# which `src/frontend/gpui/tests/test_plat48_gpui_window.nim` asserts.
plat48-gpui-window-record:
  python3 ci/test/plat48_gpui_window.py record

# PLAT-70 Part A: the GPUI window's editor and Terminal Output scrolled
# sideways by a real horizontal wheel, Shift + wheel and a bar press, on a
# headless sway (`ci/test/plat70a_gpui_window.py` says what each frame is).
plat70a-gpui-window:
  bash ci/test/plat70a-gpui-window.sh

# Measure those frames into `src/tests/visual/plat70a-gpui-window.json`, which
# `src/frontend/gpui/tests/test_plat70a_gpui_window.nim` asserts.
plat70a-gpui-window-record:
  python3 ci/test/plat70a_gpui_window.py record

# M71 (codetracer#838): the GPUI window's State, Files and VCS panes, each
# overflowing, scrolled by a real wheel and the State bar pressed, on a
# headless sway (`ci/test/m71_gpui_window.py` says what each frame is).
m71-gpui-window:
  bash ci/test/m71-gpui-window.sh

# Measure those frames into `src/tests/visual/m71-gpui-window.json`, which
# `src/frontend/gpui/tests/test_m71_gpui_window.nim` asserts.
m71-gpui-window-record:
  python3 ci/test/m71_gpui_window.py record

# PLAT-70 Part B: the GPUI window's Event Log on a headless sway — a cut cell
# hovered and a fitting one, the `…` pressed twice, the `#` separator dragged
# (`ci/test/plat70b_gpui_window.py` says what each frame is).
plat70b-gpui-window:
  bash ci/test/plat70b-gpui-window.sh

# Measure those frames into `src/tests/visual/plat70b-gpui-window.json`, which
# `src/frontend/gpui/tests/test_plat70b_gpui_window.nim` asserts.
plat70b-gpui-window-record:
  python3 ci/test/plat70b_gpui_window.py record

# The GPUI window captures, RE-TAKEN AND ASSERTED from a checkout: build
# isonim-gpui's windowed shim and virtual pointer (in its own dev shell), this
# checkout's windowed front-end against it, record `calc` / `call_pages` when
# absent, then for each of plat45 / plat47 / plat48 (default: all) capture on a
# headless sway, measure the frames into the committed record, and run the
# suite that asserts it. The `gpui-window-captures` CI job runs this.
gpui-window-captures *which:
  bash ci/test/gpui-window-captures.sh {{which}}

# PLAT-35's GPUI arm on Linux, as a REAL window: one `codetracer-gpui-window`
# per scenario in `src/tests/visual/scenarios.json`, on GuiAssert's headless
# sway, at the scenario's declared viewport, written to
# `build/plat35/gpui-window/<view>.{ppm,png}` for the Electron/GPUI parity
# pairs. A scenario with no settled frame at its declared size fails by name.
# Needs a built `replay-server` and the `calc` recording, and links the
# grammar archive `tui-prereqs` provides (a dependency below); the
# `gpui-window-captures` CI job runs this after its own captures, which build
# the same windowed shim and record `calc`. `view` names one scenario.
plat35-capture-gpui-window *view: tui-prereqs
  bash ci/test/plat35-gpui-window-capture.sh {{view}}

# CTF-P1b: every Agent Harbor story as a REAL GPUI window — the story host
# `codetracer-gpui-story` on GuiAssert's headless sway, both themes, laptop and
# sidebar sizes, frames and laid-out regions in `build/ctf-p1b/gpui/` — then
# the `agent-harbor-gpui-captures` lane, whose
# `test_ctf_p1b_gpui_capture_matches_web_layout` compares each capture's
# regions with the committed web record (PLAT-35's pane-rectangle tolerance)
# and fails on a missing or blank capture. Needs no recording. The report is
# `build/ctf-p1b/parity/report.md`; `tools/visual-review/parity-pairs.sh
# --agent-harbor` adds the side-by-side images. The lane also holds CTF-P1c's
# layout test at the playback stories' named moments, so the moment captures
# (`build/ctf-p1c/gpui/`, `CTF_P1B_MOMENTS=1`) are taken here too: a lane run
# over a stale or missing half would fail or pass on captures this run did
# not take.
ctf-p1b-gpui-captures:
  bash ci/test/ctf-p1b-gpui-story-capture.sh
  CTF_P1B_MOMENTS=1 bash ci/test/ctf-p1b-gpui-story-capture.sh
  bash ci/lib/run-nim-test-lane.sh agent-harbor-gpui-captures

# The captures of `ctf-p1b-gpui-captures`, both halves, for one round-robin
# share `<i>/<n>` of them and without the lane: the whole set is about three
# hours of windows, so CI takes it over the GPUI shards and runs the lane once
# over the union of their frames (`gpui-window-captures.yml`).
ctf-p1b-gpui-captures-shard shard:
  CTF_P1B_SHARD={{shard}} bash ci/test/ctf-p1b-gpui-story-capture.sh
  CTF_P1B_SHARD={{shard}} CTF_P1B_MOMENTS=1 bash ci/test/ctf-p1b-gpui-story-capture.sh

# CTF-P1b: every Agent Harbor story on a REAL TERMINAL — the terminal story
# host (`src/frontend/tui/agent_harbor/ah_tui_story_host.nim`) in a pty per
# story, theme and size (laptop 180x56 and sidebar 45x56 cells: 1440x900 and
# 360x900 at 8x16 px a cell), read back through TermAssert by the
# `tui-real-terminal` suite `test_ctf_p1b_tui_views_cover_web_states.nim`
# (viewmodel, cell styles and committed snapshots), each screen written as an
# SVG in its colours and rasterised to `build/ctf-p1b/tui/<id>.png`, then
# paired with the web capture of the same story in `build/ctf-p1b/parity-tui/`
# when `just ctf-p1b-web-captures` has taken it. Over the synthetic set.
ctf-p1b-tui-captures: tui-prereqs
  bash ci/test/ctf-p1b-tui-capture.sh

# CTF-P1b: one Agent Harbor story in this terminal, by its StoryBook id
# (`--list` among the ids lists them): clicks fold, filter and switch, the
# pointer opens the initiative popup; `q` ends it (it ends by itself after
# 30 s, as every snapshot app does). Needs a truecolor terminal.
ctf-p1b-tui-story story="--list" theme="dark": tui-prereqs
  #!/usr/bin/env bash
  set -euo pipefail
  flags=()
  for f in $(cat build/grammars/tui-link-flags.txt 2>/dev/null); do flags+=("--passL:${f}"); done
  AGENT_HARBOR_FIXTURES=synthetic nim c --hints:off --warnings:off --mm:orc -d:release \
    --path:src/frontend/viewmodel \
    "-d:isonimTuiGrammarArchive=${PWD}/build/grammars/libcodetracer_tui_grammars.a" \
    "${flags[@]}" --path:../TermAssertClient/src \
    --nimcache:build/nimcache/codetracer-tui-story -o:build/bin/codetracer-tui-story \
    src/frontend/tui/agent_harbor/ah_tui_story_host.nim
  if [ "{{story}}" = "--list" ]; then exec build/bin/codetracer-tui-story --list; fi
  exec build/bin/codetracer-tui-story "--story={{story}}" "--theme={{theme}}" \
    "--cols=$(tput cols)" "--rows=$(tput lines)"

# CTF-P1b's web arm: the same stories in StoryBook (`capture-storybook.mjs
# --regions`) into `build/ctf-p1b/web/`, and the browser's regions into the
# committed `src/tests/visual/agent-harbor-web-regions.json`. Re-take and
# commit it after changing a web view, a story or the region declaration.
# `--no-build` reuses a fresh StoryBook. `--known-refusals` lets the re-take
# past the stories `src/tests/visual/agent-harbor-web-known-refusals.txt`
# lists as refused today, and no others (see the script's header).
ctf-p1b-web-captures *args:
  bash ci/test/ctf-p1b-web-capture.sh {{args}}

# CTF-P1c: the web arm at the playback stories' named moments — each playback
# story of the Agent Harbor section in StoryBook, opened at each named moment
# of its scenario (the `moment` global), both themes, laptop and sidebar, into
# `build/ctf-p1c/web/`, and the browser's regions into the committed
# `src/tests/visual/agent-harbor-web-regions-at-moments.json`. Re-take and
# commit it after changing a web view, a playback story, a scenario or the
# region declaration. `--no-build` reuses a fresh StoryBook.
ctf-p1c-web-captures *args:
  bash ci/test/ctf-p1b-web-capture.sh --moments {{args}}

# CTF-P1c: the GPUI arm at the same moments — each playback story as a REAL
# GPUI window opened at each named moment (`codetracer-gpui-story --moment`),
# both themes, laptop and sidebar, into `build/ctf-p1c/gpui/` — then the
# `agent-harbor-gpui-captures` lane, whose
# `test_ctf_p1c_gpui_capture_matches_web_layout_at_moments` runs CTF-P1b's
# layout check over each moment's capture against that moment's web record.
# The lane holds CTF-P1b's test too, so this is `ctf-p1b-gpui-captures`,
# which takes both halves. The report is `build/ctf-p1c/parity/report.md`;
# `tools/visual-review/parity-pairs.sh --agent-harbor-moments` adds the
# side-by-side images.
ctf-p1c-gpui-captures: ctf-p1b-gpui-captures

# CTF-P1c: the terminal arm at the same moments — each playback story in the
# terminal story host opened at each named moment (`--moment`), both themes,
# laptop and sidebar, read back in a pty by `tui-real-terminal`'s
# `test_ctf_p1c_playback_stories_agree_at_each_moment.nim` (each screen held
# to the in-process drawing at that moment), written as an SVG in its colours
# and rasterised to `build/ctf-p1c/tui/<id>.png`, then paired with the web
# capture of the same story and moment in `build/ctf-p1c/parity-tui/`. Needs
# `just ctf-p1c-web-captures`; fails when a capture the story host lists
# (`--captures --moments`) was not written or has no web partner. Over the
# synthetic set.
ctf-p1c-tui-captures: tui-prereqs
  bash ci/test/ctf-p1b-tui-capture.sh --moments

# PLAT-69: the GPUI window as a normal desktop window — its top bar is the
# title bar — as GuiAssert scenarios on a headless sway (`PLAT69_TARGET=gnome`
# for GuiAssert's headless GNOME): the window moved, resized, maximized and
# closed through its bar, its buttons where the desktop's `button-layout`
# puts them, both front-ends opening as the `window:` setting says with one
# app id, and nothing of it where the compositor draws the frame. Builds the
# windowed front-end as `gpui-window-captures` does (that job runs it as its
# `plat69` capture), then the scenarios named (default: all four:
# plat69-window-management, plat69-button-placement, plat69-initial-window,
# plat69-server-mode). Needs `just build-once` for the desktop half.
plat69-window-chrome *scenarios:
  PLAT69_SCENARIOS="{{scenarios}}" bash ci/test/gpui-window-captures.sh plat69

# PLAT-46: the desktop's computed colour for every role the TUI also paints,
# written to src/tests/visual/answers/plat46-token-parity.electron.json for
# `tests/real_terminal/test_plat46_desktop_parity.nim`. Same Xvfb arrangement
# as `plat35-capture-electron` (its own server, `-dpi 96`), for its reasons.
[positional-arguments]
plat46-capture-electron *args:
  #!/usr/bin/env bash
  set -euo pipefail
  export CODETRACER_ELECTRON_ARGS="${CODETRACER_ELECTRON_ARGS:---no-sandbox --no-zygote --disable-gpu --disable-gpu-compositing --disable-dev-shm-usage}"
  case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*|*_NT*|Darwin)
      just test-e2e tests/visual/plat46-token-parity-capture.spec.ts "$@"
      ;;
    *)
      # Started through the shared helper, which waits for the display to
      # answer instead of sleeping (scripts/lib/own-xvfb.sh).
      . "{{justfile_directory()}}/scripts/lib/own-xvfb.sh"
      trap "own_xvfb_stop" EXIT
      own_xvfb_start -screen 0 2560x1440x24 -dpi 96 -nolisten tcp || exit 1
      just test-e2e tests/visual/plat46-token-parity-capture.spec.ts "$@"
      ;;
  esac

# PLAT-47: what the desktop shows on the `calc` recording — the first-run
# (Debug-mode) arrangement, the editor's colours as rendered, the focused
# panel's outline, the Files pane's entries and the calltrace pane's calls —
# written to src/tests/visual/answers/plat47-desktop-parity.electron.json for
# the terminal's and GPUI's parity suites. Runs this checkout's desktop
# JavaScript in a prefix of its own (scripts/plat45-desktop-prefix.sh).
[positional-arguments]
plat47-capture-electron *args:
  # Measured on Monaco: pinned to it until re-measured on the shared editor
  # (codetracer-pm issues/2026-11-23-electron-captures-pinned-to-monaco-…).
  CODETRACER_SHARED_EDITOR="${CODETRACER_SHARED_EDITOR:-0}" bash scripts/plat47-capture-electron.sh "$@"

# PLAT-48: the desktop's menu drawn from the shared Menu ViewModel (the
# verification gate: a ViewModel-only highlight change moves the DOM's), its
# shortcuts, Step Over from the menu, and the footer's labels — written to
# `src/tests/visual/answers/plat48-menu.electron.json`.
[positional-arguments]
plat48-capture-electron *args:
  bash scripts/plat48-capture-electron.sh "$@"

# The desktop's chrome as the terminal's and GPUI's are measured against it:
# the one root menu button and its cascade, each transport control's tooltip
# and the omnibar's placeholder — written to
# `src/tests/visual/answers/plat49-chrome.electron.json`.
[positional-arguments]
plat49-capture-electron *args:
  bash scripts/plat49-capture-electron.sh "$@"

# PLAT-54: the desktop's Agent Activity pane over the AA suites' replayed agent
# sessions — every evidence card and the `ct test` run card, word for word —
# written to `src/tests/visual/answers/plat54-agent-activity.electron.json`,
# which the terminal's Agent Activity suite asserts its feed against.
[positional-arguments]
plat54-capture-electron *args:
  bash scripts/plat54-capture-electron.sh "$@"

# PLAT-58: the desktop's REQUESTS panel on the RS-M4 demo session, as the
# terminal's and GPUI's Requests panes are measured against it — written to
# `src/tests/visual/answers/plat58-requests.electron.json`.
[positional-arguments]
plat58-capture-electron *args:
  bash scripts/plat58-capture-electron.sh "$@"

# PLAT-61: the desktop's Shell pane running a recorded build, as the
# terminal's and GPUI's Shell panes are measured against it — written to
# `src/tests/visual/answers/plat61-shell.electron.json`.
[positional-arguments]
plat61-capture-electron *args:
  bash scripts/plat61-capture-electron.sh "$@"

# The desktop's caption bar, strips, menu surface, right-click menus and click
# behaviours, as the terminal's and GPUI's are measured against them —
# written to `src/tests/visual/answers/plat50-desktop.electron.json`.
[positional-arguments]
plat50-capture-electron *args:
  bash scripts/plat50-capture-electron.sh "$@"

# The desktop's Terminal Output pane as the terminal's and GPUI's are measured
# against it: its lines and their computed styles, a click on a fragment, its
# screen view with the real-time scrubber and its marks — written to
# `src/tests/visual/answers/plat52-terminal.electron.json`.
[positional-arguments]
plat52-capture-electron *args:
  bash scripts/plat52-capture-electron.sh "$@"

# PLAT-53: the desktop's Test Results pane is the reference the terminal's and
# the GPUI window's are measured against: its rows before and after a real
# `ct test run` on a Noir crate with a passing and a failing test, and what a
# right-click on a row opens — written to
# `src/tests/visual/answers/plat53-test-results.electron.json`.
[positional-arguments]
plat53-capture-electron *args:
  bash scripts/plat53-capture-electron.sh "$@"

# PLAT-62: the desktop's Constraints pane is the reference the terminal's and
# the GPUI window's are measured against: its rows after a real
# `nargo info --json` over a Noir crate, where each function is declared, what
# a right-click on a row opens and where a press goes — written to
# `src/tests/visual/answers/plat62-constraints.electron.json`.
[positional-arguments]
plat62-capture-electron *args:
  bash scripts/plat62-capture-electron.sh "$@"

# PLAT-55: the desktop's Problems panel is the reference the terminal's and the
# GPUI window's are measured against: its rows after a real `nargo compile` of
# a crate with one warning and two errors in two files, its filters, and what
# a right-click and a press on a row open — written to
# `src/tests/visual/answers/plat55-problems.electron.json`.
[positional-arguments]
plat55-capture-electron *args:
  bash scripts/plat55-capture-electron.sh "$@"

# PLAT-56: the desktop's BUILD panel and status bar are the reference the
# terminal's and the GPUI window's Build Output panes are measured against:
# each line's class, text and colours after real coloured `gcc` builds (one
# failing, one passing), the verdict, the status bar's build indicator, a
# press on a located line and the history picker — written to
# `src/tests/visual/answers/plat56-build-output.electron.json`.
[positional-arguments]
plat56-capture-electron *args:
  bash scripts/plat56-capture-electron.sh "$@"

# Build-Output-Pane.md §3.2, §3.6, §3.8, §3.9, §3.11, §3.12: the desktop's
# build tasks, task picker, Stop, BUILD panel reveal and editor diagnostics,
# real `gcc` builds run by its main process (Xvfb 2560x1440 when no DISPLAY).
build-tasks-electron *args:
  bash scripts/build-tasks-electron.sh "$@"

# PLAT-59: the desktop's Visual Replay panes on the `gl_scene` visual
# recording — the reference the terminal's and GPUI's Video Player, Pixel
# History and Shader Debug panes are measured against
# (`src/tests/visual/answers/plat59-visual-replay.electron.json`).
plat59-capture-electron *args:
  bash scripts/plat59-capture-electron.sh "$@"

# PLAT-59: re-record the `gl_scene` visual recording the Visual Replay suites
# open. They open the one committed in the `examples/recordings` submodule
# (`mcr/linux-x86_64/visual-gl-scene`); this writes a new one there, to
# commit in codetracer-example-recordings.
record-visual-replay-fixture *args:
  bash scripts/record-visual-replay-fixture.sh "$@"

# PLAT-60: the desktop's Low Level Code view on the `noir_space_ship`
# recording — the reference the terminal's and GPUI's panes are measured
# against (`src/tests/visual/answers/plat60-low-level-code.electron.json`).
plat60-capture-electron *args:
  bash scripts/plat60-capture-electron.sh "$@"

# The desktop's Low Level Code view on the native (rr) recording, captured
# (`src/tests/visual/answers/plat60-native-low-level-code.electron.json`).
plat60-native-capture-electron *args:
  bash scripts/plat60-native-capture-electron.sh "$@"

# The §30a arm: the two answer producers are independent readers.
plat35-answer-independence:
  bash ci/test/plat35-answer-independence.sh

# PLAT-35 — THE GPUI PIXEL CAPTURE, WITH NO COMPOSITOR.
#
# The methodology's capture step for the GPUI front-end: one PNG per named
# view, at that view's declared viewport, rendered by the front-end's own
# process through `gpui_render_to_pixels` (`--features gpui-headless`). It
# needs no `sway`, no `grim` and no screen-recording grant, which is why it
# runs where the nine window lanes cannot — see
# `codetracer-specs/issues/2026-09-29-gpui-window-capture-lanes-are-wayland-only.md`.
#
# **An off-screen frame is NOT a window, and this recipe never claims it is.**
# PLAT-23's G1 asks that a window has been observed; `satisfiesG1: false` is in
# every census this lane writes. `plat37-capture` keeps G1.
#
# Needs the headless shim, built by the sibling that owns it:
#
#     cd ../isonim-gpui && nix develop --command just plat37-shims
#
# Target one view for a review iteration with `--only <view>`.
plat35-capture-gpui *args:
  bash ci/test/plat35-gpui-capture.sh {{args}}

# The PNG encoder the capture writes through, round-tripped against a decoder
# that is not it. NOT-A-VISUAL-GATE: it asserts the container and the filter,
# which is what a reviewer looking at a wrong picture cannot tell apart from a
# design problem.
plat35-png-encoder:
  #!/usr/bin/env bash
  set -euo pipefail
  nim c -r --hints:off --warnings:off --nimcache:build/nimcache/plat35-png \
    -o:build/plat35/png_test src/common/png_test.nim

# THE TIER-4 LEDGER'S OWN INTEGRITY. `src/tests/visual/tier4-gpui-readings.json`
# was read by NOTHING in the tree until 2026-10-02, while `tier4-review.json`
# beside it is graded in both directions — so the GPUI arm had a ledger and no
# gate over it. This re-derives the `gate` counts from the ledger's own
# `findings`, checks `gate.met` against them both ways, and checks the reading
# population against `scenarios.json`.
#
# NOT A SCORE GATE: it quarantines no reading. See the suite's header for why
# gating these scores would be a gate holding ten of twelve exceptions.
#
# Reads two JSON files and links no shim, so it needs no capture and no
# compositor; the `gpui-shell` lane compiles it with the rest of that
# directory.
plat35-ledger-integrity:
  #!/usr/bin/env bash
  set -euo pipefail
  nim c -r --hints:off --warnings:off \
    --nimcache:build/nimcache/plat35-ledger \
    -o:build/plat35/ledger_integrity \
    src/frontend/gpui/tests/test_plat35_ledger_integrity.nim

# The gate. Runs the GPUI arm live (real recording, real replay-server, real
# shadow tree) and compares it against the recorded Electron arm.
test-plat35-visual-alignment:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-plat35-visual-alignment.log) 2>&1
  bash ci/test/plat35-answer-independence.sh
  bash ci/test/editor-model-case-floor.sh PLAT-35

# ─── PLAT-37: a window that opens, and a frame a human can look at ──────────
#
# THREE RECIPES, AND THE SPLIT IS THE CAPABILITY LINE.
#
#   plat37-capture   needs a COMPOSITOR. It opens real windows on headless
#                    sway, reads the pixels back with `grim`, runs the four
#                    compositor configurations and writes `build/plat37/`.
#                    It asserts almost nothing.
#   plat37-measure   needs the FRAMES (and GuiAssert). It turns the capture
#                    into `src/tests/visual/plat37-measurements.json`, which
#                    is committed — the same arrangement as PLAT-35's
#                    recorded Electron answers, and for the same reason.
#   plat37-case-floor  needs NEITHER. It is the gate, and it runs anywhere,
#                    which is what lets `editor-model-case-floors` carry it.
#
# The shims are NOT built here. `cargo build --features gpui-backend` run from
# this repo's dev shell fails to LINK — `rust-lld: error: unable to find
# library -lxcb / -lxkbcommon / -lxkbcommon-x11`, measured 2026-09-22 —
# because those are declared in `isonim-gpui`'s own `flake.nix`. A cross-repo
# build belongs to the repo that owns it:
#
#     cd ../isonim-gpui && nix develop --command just plat37-shims
plat37-capture *args:
  bash ci/test/plat37-window-frame.sh {{args}}

plat37-measure:
  #!/usr/bin/env bash
  set -euo pipefail
  # The same two paths the `gpui-shell` lane carries, read from the one place
  # that answers that question rather than transcribed here (§30).
  # shellcheck source=/dev/null
  . ci/lib/test-lane-files.sh
  # shellcheck disable=SC2046,SC2086  # the flag string must word-split
  nim c -r --hints:off $(test_lane_extra_flags gpui-shell) \
    --nimcache:build/nimcache/plat37-measure \
    -o:build/plat37/plat37-measure \
    ci/test/plat37_measure.nim

# The rejected threshold candidates, as a runnable sweep (§36b). It adds NO
# gate of its own on purpose: asserting that the losers ARE vacuous would pin
# a property of the corpus nothing depends on.
plat37-threshold-probe:
  #!/usr/bin/env bash
  set -euo pipefail
  # shellcheck source=/dev/null
  . ci/lib/test-lane-files.sh
  # shellcheck disable=SC2046,SC2086
  nim c -r --hints:off $(test_lane_extra_flags gpui-shell) \
    --nimcache:build/nimcache/plat37-threshold-probe \
    -o:build/plat37/plat37-threshold-probe \
    ci/test/plat37_threshold_probe.nim

plat37-case-floor:
  bash ci/test/editor-model-case-floor.sh PLAT-37

# PLAT-38 — A REAL KEY, through the compositor's own `wl_seat`, into a focused
# `codetracer-gpui` window, read back from the RUST-SIDE element store.
#
# It needs the WINDOWED shim, which is built by the sibling that owns it —
# linking it needs `-lxcb`, `-lxkbcommon` and `-lxkbcommon-x11`, declared in
# `isonim-gpui`'s `flake.nix` and not in this repo's shell:
#
#     cd ../isonim-gpui && nix develop --command just plat37-shims
#
# The lane REFUSES if that shim is absent rather than running the featureless
# one, because a featureless run opens no window, receives no key, and reports
# an empty arrival list that looks exactly like a delivery failure.
plat38-capture *args:
  bash ci/test/plat38-keystroke.sh {{args}}

plat38-case-floor:
  bash ci/test/editor-model-case-floor.sh PLAT-38

# PLAT-39 — the unprivileged oracle: pixels to domain models.
#
# The whole point of this milestone is that it needs NOTHING from the
# application: no compositor, no shim, no renderer, no running binary. It reads
# committed PNGs captured from both front-ends and reconstructs the same three
# declared model types out of them. If any recipe below ever grows a dependency
# on a live process, the independence it exists to demonstrate is already gone.
plat39-case-floor:
  bash ci/test/editor-model-case-floor.sh PLAT-39

# LAW-R4: the vision producer imports nothing from viewmodel/ or the page
# objects, asserted with a DERIVED subject set and both polarities controlled.
plat39-oracle-independence:
  bash ci/test/plat39-oracle-independence.sh

# Prints what the oracle reads out of every pinned frame, next to nothing. A
# human can put this beside the screenshots. NOT-A-CI-GATE: it prints; it does
# not assert. The assertions are in `test_screen_oracle.nim`.
plat39-probe:
  #!/usr/bin/env bash
  set -euo pipefail
  nim c -r --hints:off --warnings:off --path:../GuiAssert/src \
    --nimcache:nimcache/plat39probe -o:build/plat39_probe \
    src/tests/visual/screen_oracle/plat39_probe.nim

# PLAT-39 — regenerate the committed readings record from the captured corpus.
#
# Run this after a recapture. The record is what lets the PORTABLE half of this
# milestone assert in CI, where the capture step is wired into no workflow and
# the frames therefore never exist. It refuses to write from an absent corpus:
# every reading would be `urFrameMissing` wearing the shape of an answer.
plat39-record:
  #!/usr/bin/env bash
  set -euo pipefail
  nim c -r --hints:off --warnings:off --path:../GuiAssert/src \
    --nimcache:nimcache/plat39rec -o:build/plat39_record \
    src/tests/visual/screen_oracle/plat39_record.nim

# PLAT-39 — the PORTABLE gate. Asserts the recorded readings against the
# committed DOM-derived answers, and reads NO images: no GuiAssert, no ffmpeg,
# no tesseract. This is the one that runs in CI.
#
# It is strictly weaker than `plat39-case-floor` and does not replace it: it
# cannot notice that the reader stopped working, because nothing here executes
# the reader. What it does catch is a recorded pixel-derived value disagreeing
# with a DOM-derived one, and those two share no code.
plat39-record-gate:
  nim c -r --hints:off --warnings:off --nimcache:nimcache/plat39recgate \
    -o:build/test_plat39_record \
    src/tests/visual/screen_oracle/test_plat39_record.nim

# Pixel geometry and title classification, using constructed rasters rather
# than the live capture corpus. This runs in the screen-oracle lane even on a
# host without a window server or captured frames.
test-pane-census:
  nim c -r --hints:off --warnings:off --path:../GuiAssert/src \
    --nimcache:nimcache/pane-census -o:build/test_pane_census \
    src/tests/visual/screen_oracle/test_pane_census.nim

# PLAT-42 — record the GPUI editor's debugger surfaces from the SHIPPED binary.
# Headless (`--report-plan`), but needs `just build-gpui`, the isonim-gpui shim
# and the calc recording — none of which CI has — so the measurement is taken
# here and committed, and `plat42-case-floor` asserts the record anywhere.
plat42-surfaces-record:
  python3 ci/test/plat42_surfaces_record.py

plat42-case-floor:
  bash ci/test/editor-model-case-floor.sh PLAT-42

# PLAT-42 — the frame budget measured in a real window (reported with the host
# load, never asserted against a constant), and the four surfaces framed in
# real windows with their pixel twins. Both need a compositor and a binary
# built against the windowed shim (see each script's header).
plat42-frame-budget:
  bash ci/test/plat42-frame-budget.sh

plat42-frames-record:
  python3 ci/test/plat42_frames_record.py

plat42-surfaces-window:
  bash ci/test/plat42-surfaces-window.sh

plat42-window-record:
  #!/usr/bin/env bash
  set -euo pipefail
  nim c -r --hints:off --warnings:off --path:../GuiAssert/src \
    --nimcache:nimcache/plat42win -o:build/plat42_window_record \
    src/tests/visual/screen_oracle/plat42_window_record.nim

# PLAT-43 — the keymap selector's counted floor (Tier 1), and its pty half
# against the shipped binary.
plat43-case-floor:
  bash ci/test/editor-model-case-floor.sh PLAT-43

# PLAT-44 — the GPUI editing arm: the counted floor (portable suites), and the
# window lane (a real keystroke through a real compositor changes the file).
plat44-case-floor:
  bash ci/test/editor-model-case-floor.sh PLAT-44

plat44-edit-window:
  bash ci/test/plat44-edit-window.sh

# Read the window run's frames through PLAT-39's pixel reader and commit the
# record `test_plat44_edit_window.nim` asserts over. Needs `tesseract`.
plat44-window-record:
  #!/usr/bin/env bash
  set -euo pipefail
  nim c -r --hints:off --warnings:off --path:../GuiAssert/src \
    --nimcache:nimcache/plat44rec -o:build/plat44_window_record \
    src/tests/visual/screen_oracle/plat44_window_record.nim

# PLAT-44 — PLAT-34's sequences typed into a REAL window. Three steps: the
# plan (the keys each reachable sequence takes, from the same translation the
# headless suite uses), the window run (one sway, one window per sequence,
# `wtype` typing, the file and the exit caret recorded, plus a negative twin),
# and the committed record `test_plat44_sequences_window.nim` asserts over.
plat44-sequences-plan:
  nim c -r --hints:off --warnings:off --path:src/frontend/viewmodel \
    --nimcache:nimcache/plat44plan -o:build/plat44_sequences_plan \
    ci/test/plat44_sequences_plan.nim

plat44-sequences-window:
  bash ci/test/plat44-sequences-window.sh

plat44-sequences-record:
  python3 ci/test/plat44_sequences_window_record.py

# PLAT-40 — every pane producer has a caller a USER can reach.
#
# *A unit test is a production caller as far as a coverage tool is concerned,
# and is not one as far as a user is concerned.* This gate is `grep` for the
# call site run against the shipped tree, which is the only instrument that
# finds the campaign's signature defect — the mechanism works and nothing feeds
# it. It needs no toolchain and no build, so it costs nothing to run often.
plat40-production-callers:
  bash ci/test/plat40-production-callers.sh

# PLAT-40 — DIFF-9: the call trace, event log and breakpoint list, read OFF
# THE SCREEN of the native window and of the desktop. Three recipes, split on
# the capability line exactly as PLAT-37's are:
#
#   plat40-capture-window    needs a COMPOSITOR and the windowed binary
#                            (CODETRACER_PLAT40_BIN, built with
#                            -d:gpuiShimPath): `ci/test/plat40-panes-window.sh`.
#   plat40-capture-electron  needs Xvfb and the built desktop app.
#   plat40-record            needs the frames and GuiAssert; writes the
#                            committed `src/tests/visual/plat40-readings.json`.
#
# The gate itself (`test_plat40_producers.nim`, in the `tui` lane) asserts over
# the record and runs everywhere.
plat40-capture-window:
  bash ci/test/plat40-panes-window.sh

[positional-arguments]
plat40-capture-electron *args:
  #!/usr/bin/env bash
  set -euo pipefail
  export CODETRACER_ELECTRON_ARGS="${CODETRACER_ELECTRON_ARGS:---no-sandbox --no-zygote --disable-gpu --disable-gpu-compositing --disable-dev-shm-usage}"
  case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*|*_NT*|Darwin)
      just test-e2e tests/visual/plat40-panes-capture.spec.ts "$@"
      ;;
    *)
      # A screen LARGER than the 1920x1080 window, as PLAT-35's capture uses:
      # on a 1920x1080 screen the window's content area lands at 1920x1081
      # and the capture refuses it.
      # Started through the shared helper, which waits for the display to
      # answer instead of sleeping (scripts/lib/own-xvfb.sh).
      . "{{justfile_directory()}}/scripts/lib/own-xvfb.sh"
      trap "own_xvfb_stop" EXIT
      own_xvfb_start -screen 0 2560x1440x24 -dpi 96 -nolisten tcp || exit 1
      just test-e2e tests/visual/plat40-panes-capture.spec.ts "$@"
      ;;
  esac

plat40-record:
  nim c -r --hints:off --warnings:off --path:../GuiAssert/src \
    --nimcache:nimcache/plat40rec -o:build/plat40_record \
    src/tests/visual/screen_oracle/plat40_record.nim

# PLAT-41 — the thirteen panes, both front-ends, from RUNS: the native window
# (its plan's per-pane census, and a frame of the eight newly expressed panes
# for PLAT-39's reader) and the desktop's DOM census at the same stop. Split
# on the capability line as PLAT-40's recipes are; the gate
# (`test_plat41_parity.nim`, in the `tui` lane) asserts the committed record.
plat41-capture-window:
  bash ci/test/plat41-panes-window.sh

[positional-arguments]
plat41-capture-electron *args:
  #!/usr/bin/env bash
  set -euo pipefail
  export CODETRACER_ELECTRON_ARGS="${CODETRACER_ELECTRON_ARGS:---no-sandbox --no-zygote --disable-gpu --disable-gpu-compositing --disable-dev-shm-usage}"
  case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*|*_NT*|Darwin)
      just test-e2e tests/visual/plat41-parity-capture.spec.ts "$@"
      ;;
    *)
      # Started through the shared helper, which waits for the display to
      # answer instead of sleeping (scripts/lib/own-xvfb.sh).
      . "{{justfile_directory()}}/scripts/lib/own-xvfb.sh"
      trap "own_xvfb_stop" EXIT
      own_xvfb_start -screen 0 2560x1440x24 -dpi 96 -nolisten tcp || exit 1
      just test-e2e tests/visual/plat41-parity-capture.spec.ts "$@"
      ;;
  esac

plat41-record:
  nim c -r --hints:off --warnings:off --path:../GuiAssert/src \
    --nimcache:nimcache/plat41rec -o:build/plat41_record \
    src/tests/visual/screen_oracle/plat41_record.nim

# The rejected change-fraction thresholds, as a runnable sweep (§36b). It adds
# NO gate of its own on purpose: asserting that the losers ARE vacuous would
# pin a property of the corpus nothing depends on, and would make a future
# improvement to the capture fail a check about roads not taken.
plat38-threshold-probe:
  #!/usr/bin/env bash
  set -euo pipefail
  if [ ! -f build/plat38/vision-before.ppm ] || [ ! -f build/plat38/vision-after.ppm ]; then
    echo "PLAT-38: no captured frames in build/plat38/. Run \`just plat38-capture\` first."
    echo "This probe re-takes a MEASUREMENT; it cannot invent the frames."
    exit 1
  fi
  for t in 0.0001 0.001 0.002 0.01 0.05; do
    python3 - build/plat38/vision-before.ppm build/plat38/vision-after.ppm \
      build/plat38/vision-blank.ppm "$t" <<'PY'
  import sys
  sys.path.insert(0, "ci/test")
  from plat38_frames import read_ppm, changed_fraction
  b, a, z, t = read_ppm(sys.argv[1]), read_ppm(sys.argv[2]), read_ppm(sys.argv[3]), float(sys.argv[4])
  ch = changed_fraction(b[2], a[2])
  bl = changed_fraction(z[2], z[2])
  print("threshold %-8s key-change %.6f %-8s blank %.6f %s" % (
      t, ch, "PASS" if ch > t else "VACUOUS", bl, "PASS" if bl < t else "FAILS-CONTROL"))
  PY
  done

test-ui-selection: build-once build-tui
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-ui-selection.log) 2>&1
  bash ci/lib/run-nim-test-lane.sh ui-selection

# `ct host` admits a client only with the session secret it printed in its URL
# (or was given in CODETRACER_HOST_SESSION_SECRET) and only from its own page's
# origin: src/tests/ct_host/test_ct_host_socket_requires_session_secret_and_origin.nim
# drives the real `ct host` over HTTP, engine.io polling and WebSocket.
# src/tests/ct_host/test_ct_host_sessions_are_isolated_per_client.nim plays three
# clients' pages against one real `ct host`: each gets its own replay and session
# (CLI/ct/host.md, "Sessions are isolated").
# src/tests/ct_host/test_ct_host_killed_leaves_no_process_behind.nim signals or
# SIGKILLs the real `ct host` alone and checks that its node server,
# session-manager and replay end with it (CLI/ct/host.md, "Corner Cases").
# src/tests/ct_host/test_ct_host_refuses_an_unreadable_container_by_name.nim
# hands the real `ct host --trace-path` a container version it does not read and
# requires one `ct host: error:` line carrying the reader's refusal, a non-zero
# exit and no stack trace; a `--manifest` naming such a container must end the
# same way, on the manifest's own error line.
test-ct-host-admission: build-once
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-ct-host-admission.log) 2>&1
  bash ci/lib/run-nim-test-lane.sh ct-host-admission

# `ct host --manifest` given a recording manifest of kind mcr_slices imports the
# slice its replayStart names (sliceKey) or, when it names none, the slice
# CODETRACER_START_SLICE_KEY names; refuses one it does not list; and without
# either opens the first:
# src/tests/ct_host_manifest/test_ct_host_manifest_opens_the_named_slice.nim
# hosts two different recordings as two slices and reads which one the real
# session serves over its socket.
test-ct-host-manifest: build-once
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-ct-host-manifest.log) 2>&1
  bash ci/lib/run-nim-test-lane.sh ct-host-manifest


# RS-M12: assert no recorder writes a sidecar manifest any more.
#
# `src/tests/gui/tests/request-panel/no_sidecar_manifests_test.nim` runs each
# recorder sibling's own `record-request-panel-fixture` recipe — the same real
# recording run that produced the checked-in fixtures — into a scratch
# directory, with `CODETRACER_SPAN_MANIFEST` deliberately SET, and requires
# that no `session_manifest.jsonl` / `codetracer_spans.jsonl` appears anywhere
# the run could have written one.  Setting the retired opt-in is what makes it
# a proof that the write path is GONE rather than a snapshot of today's
# defaults.
#
# It is excluded from `test-vm-native` / `test-vm-js` because it needs six
# recorder toolchains, which is exactly what the checked-in fixtures exist to
# spare that lane.  A sibling that is not checked out is reported through the
# same `MISSING-RECORDER SKIP:` marker `test-vm-recorder-gated` uses, and the
# test's own zero-test guard fails an all-skipped run so a sibling-less
# environment cannot masquerade as a pass.
test-no-sidecar-manifests: vm-test-prereqs
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-no-sidecar-manifests.log) 2>&1
  echo "=== RS-M12 sidecar retirement (real recording per language) ==="
  f=src/tests/gui/tests/request-panel/no_sidecar_manifests_test.nim
  name=$(basename "$f" .nim)
  cache="$(ci/lib/nim-cache-root.sh)/vm-native-$name"
  nim c -r --hints:off \
    --path:src/frontend/viewmodel \
    --nimcache:"$cache" \
    -o:"$cache/$name" \
    "$f"

# Compile + run the `ct` CLI's trace-layer unit suites
# (src/ct/trace/*_test.nim).
#
# These are Nim `unittest` suites over the recording-folder shape
# detector, the session-manifest open path, CTFS source materialization,
# path handling and `ct host`'s idle-timeout parser.  They were invoked
# by nothing: `test-vm` globs only src/tests/gui/tests, and
# `test-vm-recorder-gated` only src/frontend/viewmodel/tests/unit, so
# every file under src/ct/trace was a test that never ran.  They are
# pure-Nim, need no recorder sibling and no display, so they belong in
# their own cheap lane rather than gated behind either of those.
test-ct-trace-units:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-ct-trace-units.log) 2>&1
  bash ci/lib/run-nim-test-lane.sh ct-trace-units

# Compile + run the `ct upload` MCR-enrichment unit suites
# (src/ct/online_sharing).
#
# DISCOVERED, not enumerated.  This recipe used to carry a four-name list and a
# comment explaining that the list was deliberate ("Every OTHER `*_test.nim`
# there must be listed below; if you add one, add it here, because a name list
# silently omits what it forgets").  The comment was right about the mechanism
# and wrong about the remedy: the milestone that wrote it added
# `upload_wire_format_test.nim` by name and missed `collab_invite_url_test.nim`
# sitting in the same directory — while asserting there was "one other
# `*_test.nim` file in that directory" when there were two.
#
# So the rule is inverted now.  ci/lib/test-lane-files.sh globs the directory
# and rejects exactly one file by name: `online_sharing_test.nim`, a live
# upload/download/delete round-trip against the sharing service, which has its
# own compile-only lane (`just test-online-sharing-compile`).  A new suite in
# this directory runs on the next CI run without anyone editing anything, and
# ci/test/test-lane-coverage.sh fails by name if one ever slips out again.
#
# The lane's files need `-d:ssl -d:useOpenssl3` because `api_client.nim` pulls
# in `std/net`'s `newContext`; none of them opens a TLS connection.  Those
# flags live with the lane definition, not here.
test-mcr-enrichment-units:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-mcr-enrichment-units.log) 2>&1
  bash ci/lib/run-nim-test-lane.sh mcr-enrichment-units

# Compile + run the recorder-gated ViewModel headless tests that live under
# src/frontend/viewmodel/tests/unit/ (the column-aware / formatted-view /
# statement-step suites).  These are NOT covered by `test-vm` above, which
# only globs src/tests/gui/tests/*_test.nim — these files are named
# test_*_vm.nim and sit in the viewmodel unit dir, so without this recipe they
# never ran in CI at all.
#
# Each of these tests drives a real recorder (the JS recorder for the core M1
# column-breakpoint / formatted-view / statement-step cases) plus the same-repo
# replay-server, then asserts column/value flow end-to-end.  They route a
# missing recorder sibling through recorder_gate's uniform
# `MISSING-RECORDER SKIP:` marker rather than failing.  To make them actually
# RUN (instead of silently skipping) this recipe first builds the JS recorder
# sibling via scripts/build-siblings.sh (the canonical `direnv exec <repo> just
# build` path) and ensures replay-server is built, then guards against the
# vacuous all-skipped outcome so a missing recorder can't masquerade as a pass.
test-vm-recorder-gated: vm-test-prereqs
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p test-logs
  exec > >(tee test-logs/test-vm-recorder-gated.log) 2>&1
  echo "=== Recorder-gated ViewModel tests (JS recorder + replay-server) ==="

  # Build the JS recorder sibling so CODETRACER_JS_RECORDER_PATH resolves and
  # the JS-gated tests run for real.  build-siblings.sh reports its own
  # per-repo PASS/SKIP/FAIL and exits non-zero on a build failure.
  bash scripts/build-siblings.sh --only codetracer-js-recorder

  # replay-server is a same-repo artefact the tests fail loudly without. Build
  # one only when NONE of the places the suites search holds it: the search
  # order is src/common/replay_server_path.nim's (the authority; restated here
  # because a recipe cannot import Nim). Checking cargo's trees alone made a
  # `repro`-built checkout, whose engine is in src/build-<config>-repro/bin,
  # run a redundant `cargo build` on every invocation.
  _ct_rs_config="${CODETRACER_CONFIG:-debug}"
  _ct_rs_found=""
  for _ct_rs in \
      "${REPLAY_SERVER_BIN:-}" \
      ${CT_BUILD_OUT_ROOT:+"${CT_BUILD_OUT_ROOT}/bin/replay-server"} \
      ${CODETRACER_BUILD_DIR:+"${CODETRACER_BUILD_DIR}/bin/replay-server"} \
      "src/build-${_ct_rs_config}-repro/bin/replay-server" \
      "src/build-${_ct_rs_config}/bin/replay-server" \
      src/db-backend/target/debug/replay-server \
      src/db-backend/target/release/replay-server; do
    if [ -n "${_ct_rs}" ] && [ -f "${_ct_rs}" ]; then
      _ct_rs_found="${_ct_rs}"
      break
    fi
  done
  if [ -z "${_ct_rs_found}" ]; then
    echo "Building replay-server (db-backend) ..."
    (cd src/db-backend && cargo build --bin replay-server)
  else
    echo "Using replay-server: ${_ct_rs_found}"
  fi

  # Discover the sibling recorders / tools the tests look up by env var.
  source scripts/detect-siblings.sh
  # Shared classifier: exit status before the [OK]/[FAILED] tally.
  source ci/lib/test-lane-report.sh
  # The file SET comes from the lane definition, not from a second copy of the
  # selection rule kept here.  It used to be an inline `find` for
  # `test_column_*_vm.nim` / `test_formatted_view_step_*_vm.nim` /
  # `test_statement_step_*_vm.nim`, and when ci/lib/test-lane-files.sh moved
  # `vm-recorder-gated` to selecting by its `recorder_gate` IMPORT, this loop
  # went on globbing names — so `test_js_subdir_trace_vm.nim`, which had just
  # been subtracted from `vm-unit` for depending on a recorder, was run by no
  # recipe at all.  ci/test/test-lane-coverage.sh could not see it, because
  # that guard reads lane DEFINITIONS and the definition did claim the file.
  # A lane whose recipe and whose definition disagree is a lane that reports
  # on a set nobody chose.
  source ci/lib/test-lane-files.sh

  failed=0
  passed=0
  skipped=0
  for f in $(test_lane_files vm-recorder-gated); do
    name=$(basename "$f" .nim)
    cache="$(ci/lib/nim-cache-root.sh)/vm-gated-$name"
    echo -n "  $f ... "
    output=$(nim c -r --hints:off \
      --path:src/frontend/viewmodel \
      --nimcache:"$cache" \
      -o:"$cache/$name" \
      "$f" 2>&1) && rc=0 || rc=$?
    oks=$(echo "$output" | grep -c '\[OK\]' || true)
    fails=$(echo "$output" | grep -c '\[FAILED\]' || true)
    skips=$(echo "$output" | grep -c 'MISSING-RECORDER SKIP:' || true)
    verdict=$(classify_test_run "$rc" "$oks" "$fails")
    if [ "$verdict" = "crashed" ]; then
      # First, ahead of every count and even ahead of the skip branch: a
      # signalled death makes the counts a prefix of the run, and a missing
      # recorder never kills a process with a signal.
      test_run_headline "$verdict" "$rc" "$oks" "$fails"
      echo "$output" | tail -30 | sed 's/^/    /'
      failed=$((failed + 1))
    elif [ "$fails" -gt 0 ]; then
      echo "FAILED ($oks OK, $fails FAILED, exit $rc)"
      echo "$output" | grep '\[FAILED\]' | sed 's/^/    /'
      failed=$((failed + 1))
    elif [ "$skips" -gt 0 ]; then
      echo "SKIPPED (missing recorder)"
      echo "$output" | grep 'MISSING-RECORDER SKIP:' | head -1 | sed 's/^/    /'
      skipped=$((skipped + 1))
    elif [ "$rc" -ne 0 ] && [ "$oks" -gt 0 ]; then
      # Green cases over a red process.  See `classify_test_run` in
      # ci/lib/test-lane-report.sh for the two ways that happens; both are
      # silent unless the exit code is read.  Ordered after the skip branch so
      # a recorder-gated skip is unaffected — the signalled-death case is
      # handled ahead of everything, at the top of this chain.
      echo "FAILED WITHOUT A [FAILED] LINE (exit $rc, $oks OK)"
      echo "$output" | tail -30 | sed 's/^/    /'
      failed=$((failed + 1))
    elif [ "$oks" -eq 0 ]; then
      echo "COMPILE ERROR / no tests ran"
      echo "$output" | grep 'Error:' | head -2 | sed 's/^/    /'
      failed=$((failed + 1))
    else
      echo "OK ($oks tests)"
      passed=$((passed + 1))
    fi
  done

  echo ""
  echo "Recorder-gated VM: $passed passed, $skipped skipped, $failed failed"
  # Zero-test guard (Cross-Repo-CI-Integration.md "Zero-Test Guard"): when CI
  # builds the JS recorder sibling, these tests MUST run — an all-skipped /
  # all-empty outcome means the recorder wasn't actually wired in, which is a
  # silent cross-repo coverage gap, so fail it.
  if [ "$failed" -gt 0 ]; then
    exit 1
  fi
  if [ "$passed" -eq 0 ]; then
    echo "ERROR: no recorder-gated ViewModel test ran (all skipped/empty)." >&2
    echo "  The JS recorder sibling was expected to be built — see" >&2
    echo "  codetracer-specs/Testing/Cross-Repo-CI-Integration.md (Zero-Test Guard)." >&2
    exit 1
  fi

# Run the headless agentic CodeTracer matrix. This invokes Agent Harbor's
# existing CodeTracer contract E2E tests for the real REST/scenario side, then
# runs the CodeTracer service/ViewModel/DeepReview headless matrix.
test-codetracer-agentic-headless-matrix:
  bash scripts/test-codetracer-agentic-headless.sh matrix

# Run the agentic headless matrix plus adjacent DAP, backend-manager,
# ViewModel, and collaboration regression coverage.
test-codetracer-agentic-regression-gate:
  bash scripts/test-codetracer-agentic-headless.sh regression

# Run the focused GUI E2E tests for the worktree-isolated agentic workflow.
test-e2e-agentic-worktree:
  bash scripts/test-agentic-worktree-gui.sh

# Optional AgentFS/snapshot-daemon agentic E2E contract. This target does not
# start privileged daemons; without explicit CODETRACER_AGENTFS_E2E=1 and an
# already-running AgentFS/Agent Harbor setup, the Playwright test records a
# precise runtime skip.
test-e2e-agentic-agentfs-optional:
  bash "${CODETRACER_REPO_ROOT_PATH}/ci/lib/npm-install.sh" "${CODETRACER_REPO_ROOT_PATH}/src/tests/gui" && \
    cd "${CODETRACER_REPO_ROOT_PATH}/src/tests/gui" && \
    npx playwright test --workers=1 \
      tests/agentic-coding/agentic-agentfs-optional.spec.ts

developer-setup *flags:
  bash scripts/developer-setup.sh {{flags}}

# Capture automated animations for the README in animated WebP format (for review).
# The results will be placed in test-results/readme-animations-review/
capture-readme-animations-review:
  bash scripts/docs/capture-readme-animations.sh

# ─── CodeTracer TUI benchmarks (CTUI-14) ────────────────────────────────────
#
# `metacraft-dev-guidelines/policies/continuous-benchmarking.md` §1: "every
# benchmark must be runnable with a single `just` command", `just bench` for the
# full suite and `just bench --quick` for the abbreviated CI run. §2 and §3: the
# run writes `bench-results/benchmark_results.json` in github-action-benchmark
# format and a self-contained `bench-results/report.html`.
#
# BUILT WITH `-d:release`, and that is a decision rather than a default.  The
# fuzzy-palette gate is the reason: CTUI-10 measured it at 3.88 ms idle and
# 7.13 ms under 2x oversubscription against an 8 ms gate ON A DEBUG BUILD, with
# 7 of 9 runs over.  A performance figure taken from a build nobody ships is a
# figure a gate cannot be set from.
#
# Depends on `build-tui` because four of the metrics are properties of the
# SHIPPED PROCESS — cold start, time to a usable debugger, resident set and
# idle CPU — and are measured by spawning it in a real pty.  The other four are
# properties of the render path and run in process against a real recording,
# opened through a real `replay-server`; there is no mock in the suite.
#
# The human-readable summary goes to STDERR (policy §1) and every figure carries
# the host's load average, because a benchmark number without one cannot be
# compared with another.
build-tui-benchmarks: tui-prereqs build-tui
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p build/bin build/nimcache
  link_flags=""
  if [ -r build/grammars/tui-link-flags.txt ]; then
    link_flags=$(sed 's/^/--passL:/; s/ / --passL:/g' \
      build/grammars/tui-link-flags.txt)
  fi
  nim c -d:release --path:src/frontend/viewmodel ${link_flags} \
    "-d:isonimTuiGrammarArchive=${PWD}/build/grammars/libcodetracer_tui_grammars.a" \
    --nimcache:build/nimcache/tui-benchmarks \
    -o:build/bin/tui-benchmarks \
    src/frontend/tui/benchmarks/tui_benchmarks.nim
  echo "built build/bin/tui-benchmarks"

bench *args: build-tui-benchmarks
  ./build/bin/tui-benchmarks {{args}}

# PLAT-24 — the text-store measurement that decided what an editable source
# document is stored in (Editor-ViewModel.md §4).
#
# `-d:release` is FORCED rather than optional, and the recipe says why:
# Verification-Harness-Traps.md §28b — a timing quotes its build, and a figure
# taken at a different optimisation level or under a different memory manager
# is a figure about a different program. The binary prints the build it was
# compiled with beside every number, so the two cannot come apart.
#
# It runs BOTH candidate stores in one process, interleaved round by round, and
# prints both ratios against the same gate: a gate whose losing arm is never
# executed is a gate nobody has seen fail. Corpus manifests land in
# `test-logs/plat24/`.
#
#   just bench-text-store                       # 1K, 40K, 200K, two takes
#   just bench-text-store --sizes=1000 --takes=1 --rounds=5      # quick
#   just bench-text-store --grapheme-only --sizes=200000         # §4.5 alone,
#       retaken against the eighteen-document Unicode corpus, with the ASCII arm
#       and the cluster-dense arm sampled by ONE function and measured in the
#       SAME round. See Editor-ViewModel.md §4.5a.
bench-text-store *args:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p build/bin build/nimcache test-logs/plat24
  nim c -d:release --hints:off \
    --nimcache:build/nimcache/text-store-bench \
    -o:build/bin/text-store-bench \
    src/frontend/viewmodel/benchmarks/text_store_bench.nim
  ./build/bin/text-store-bench {{args}} 2>&1 | tee test-logs/plat24/bench.log

# The shared editing core's speed on the documents an editor has to stay
# interactive on: 100,000 lines, 1,000,000 lines (`--sizes=100k,1M`, ~8 GB
# of memory today), very long lines and 1,000 cursors. Per-operation CPU-time
# medians over interleaved rounds; `--check` fails on any scenario over its
# ceiling. The budgets, the ceilings and why each is what it is are in
# `src/frontend/viewmodel/benchmarks/editor_core_bench.nim`; recorded runs are
# in `bench-results/editor-core/`.
#
#   just bench-editor-core                          # native, 100k, 7 rounds
#   just bench-editor-core --check --rounds=5       # what CI runs
#   just bench-editor-core --sizes=100k,1M --rounds=3
#   just bench-editor-core-js --rounds=3            # the desktop's build
#   just bench-editor-core-js --only=apply/ --sizes=100k,1M --rounds=7
#                                 # the apply binding against plain Nim, with
#                                 # the verdict its exception is held to
#   just bench-editor-core-wasm --rounds=3          # wasm32 under node
bench-editor-core *args:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p build/bin build/nimcache test-logs/editor-core-bench
  nim c -d:release --hints:off --warnings:off \
    --nimcache:build/nimcache/editor-core-bench \
    -o:build/bin/editor-core-bench \
    src/frontend/viewmodel/benchmarks/editor_core_bench.nim
  ./build/bin/editor-core-bench {{args}} 2>&1 | tee test-logs/editor-core-bench/native.log

# The same suite on the JavaScript backend, which is what the desktop's
# shared editor runs, under node.
bench-editor-core-js *args:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p build/bin build/nimcache test-logs/editor-core-bench
  nim js -d:nodejs -d:release --hints:off --warnings:off \
    --nimcache:build/nimcache/editor-core-bench-js \
    -o:build/bin/editor-core-bench.js \
    src/frontend/viewmodel/benchmarks/editor_core_bench.nim
  node --expose-gc --max-old-space-size=8192 build/bin/editor-core-bench.js {{args}} 2>&1 \
    | tee test-logs/editor-core-bench/js.log

# The same suite compiled to wasm32 with Emscripten (the flags the
# `vm-unit-wasm` lane uses, optimised, with room for a 4 GB heap), under node.
bench-editor-core-wasm *args:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p build/bin build/nimcache test-logs/editor-core-bench
  nim c -d:release --hints:off --warnings:off \
    --cpu:wasm32 --os:linux -d:emscripten \
    --cc:clang --clang.exe:emcc --clang.linkerexe:emcc \
    --mm:orc --threads:off --passC:-O2 --passL:-O2 \
    --passL:-sSTACK_SIZE=8388608 --passL:-sNODERAWFS=1 \
    --passL:-sALLOW_MEMORY_GROWTH=1 --passL:-sMAXIMUM_MEMORY=4GB \
    --passL:-sEXIT_RUNTIME=1 \
    --nimcache:build/nimcache/editor-core-bench-wasm \
    -o:build/bin/editor-core-bench-wasm.js \
    src/frontend/viewmodel/benchmarks/editor_core_bench.nim
  node build/bin/editor-core-bench-wasm.js {{args}} 2>&1 \
    | tee test-logs/editor-core-bench/wasm.log

# PLAT-24's COUNTED TARGET, gated.
#
# Editor-Model-Conformance-Suite.md §10.1 puts two numbers in two units in two
# homes: the assertion count lives in each suite as `const ExpectedAssertions`
# and is asserted by the suite against its own runtime tally, and the CASE FLOOR
# lives in the milestone on a `FLOOR: <n> cases` line. This gate is the second
# half — it reads that line out of the sibling `codetracer-specs` checkout at run
# time (never transcribed), fails BY NAME when the checkout is absent rather than
# skipping, and requires every named suite to contribute at least one `[OK]`.
#
# It gates PLAT-24 and nothing else, deliberately: a generic lane mechanism would
# change every lane's pass condition at once, and §10.1 assigns that elsewhere.
plat24-case-floor:
  bash ci/test/editor-model-case-floor.sh PLAT-24

# PLAT-25's COUNTED TARGET, gated by the SAME script.
#
# The gate also runs §7.1's two-way count over §3.1's `LAW-A*` table: ten ids
# published, ten ids run, both directions, cardinality asserted, and a killer
# cell that is empty or an em dash fails — because "an arm with no stated
# killer is not admitted".
plat25-case-floor:
  bash ci/test/editor-model-case-floor.sh PLAT-25

# PLAT-26's COUNTED TARGET, gated by the SAME script.
#
# The law-table oracle is PARAMETERISED rather than copied: PLAT-26 needs the
# same §7.1 two-way count over §3.2's `LAW-S*` table — six ids published, six
# ids run, both directions, cardinality asserted, and a killer cell that is
# empty or an em dash fails. A second script would have been a second parser
# and a second place for the grammar to drift.
plat26-case-floor:
  bash ci/test/editor-model-case-floor.sh PLAT-26

# PLAT-27's, PLAT-28's and PLAT-29's COUNTED TARGETS, gated by the SAME script.
#
# THESE THREE WERE MISSING UNTIL 2026-09-18 and the gap is worth naming rather
# than quietly filling: `ci/test/editor-model-case-floor.sh` grew table entries
# for PLAT-27 and PLAT-28 when those milestones landed, and neither added the
# recipe that runs it. A gate with an entry and no caller is a gate nobody runs,
# which is the campaign's own recurring defect arriving through a `just` target
# instead of through an assertion. PLAT-29 adds all three.
plat27-case-floor:
  bash ci/test/editor-model-case-floor.sh PLAT-27

plat28-case-floor:
  bash ci/test/editor-model-case-floor.sh PLAT-28

plat29-case-floor:
  bash ci/test/editor-model-case-floor.sh PLAT-29

# PLAT-30's COUNTED TARGET: 621 cases over the vocabulary's two suites. The
# same script, the same `FLOOR:` parser, one more table entry — and a recipe in
# the same commit as the entry, which is the gap the comment above records
# PLAT-29 closing for three milestones at once.
plat30-case-floor:
  bash ci/test/editor-model-case-floor.sh PLAT-30

# PLAT-34's COUNTED TARGET: 58 cases over `DIFF-1`'s two halves.
#
# The second of its two suites is NATIVE-ONLY and needs the `tui` lane's link
# flags — it paints the terminal's editor into a real `StyledGrid` and renders
# the GPUI editor into the real Rust shadow tree, so it links `isonim_tui` AND
# `isonim_gpui`. The gate reads those flags out of `ci/lib/test-lane-files.sh`
# rather than carrying a second copy of them; see its table entry.
plat34-case-floor:
  bash ci/test/editor-model-case-floor.sh PLAT-34

# EVERY COUNTED TARGET IN THE CAMPAIGN, AND THIS IS THE RECIPE A LANE CALLS.
#
# WHAT WAS WRONG, MEASURED RATHER THAN ASSERTED
# ---------------------------------------------
# `ci/test/shell-gate-coverage.sh` has been reporting
# `ci/test/editor-model-case-floor.sh` as an UNRECORDED DARK GATE — reachable
# from no workflow lane, no recipe a lane calls, and no other reachable script.
# The seven recipes above are all of the second kind: a person types them. So
# every `FLOOR:` line published in `CodeTracer-Platform.milestones.org` for
# PLAT-24 … PLAT-30, and every `LAW-*` two-way count this script performs for
# five of them, proved nothing in CI — for six milestones, since PLAT-24.
#
# That is this campaign's signature defect (work goes into a gate, the gate goes
# into the tree, nothing runs it), found in the mechanism built to catch it, by
# the guard built to catch THAT. The guard was right and was being read as
# noise.
#
# THE COST, BECAUSE "IT ADDS RUNTIME WHILE CAPACITY IS SHORT" IS A REAL
# ARGUMENT AND HAS TO BE ANSWERED WITH A NUMBER
# ---------------------------------------------------------------------
# Measured 2026-09-19 on one host, `~/.cache/nim/test_editor_*_d` deleted first
# so every suite is a cold compile, all seven milestones in one pass:
#
#     PLAT-24 11s   PLAT-25  7s   PLAT-26 20s   PLAT-27 18s
#     PLAT-28  8s   PLAT-29 14s   PLAT-30  9s        TOTAL 92s
#
# Ninety-two seconds of gate, cold, for fourteen suites; `1m51s` measured
# through THIS recipe end to end, which is the number CI actually pays and
# includes `just`'s own start-up per invocation. It is not free — these suites
# also compile in `vm-unit`, so this is a second compile of most of them — but
# "prohibitive" it is not, and the runtime was the whole of the case for leaving
# six milestones' floors unenforced. A cost argument that has not been measured
# is an estimate, and this one was off by the margin between two minutes and a
# reason. The recipe-level figure is the one quoted in the workflow step, because
# quoting the smaller of two measurements you have taken is the same defect one
# size down.
#
# WHY ONE RECIPE AND NOT SEVEN STEPS. `shell-gate-coverage.sh` walks from
# workflow roots through recipes to scripts, so ONE recipe a lane calls is what
# turns the script on; seven steps would be seven places for the next milestone
# to be forgotten. The milestone ids are LITERAL here for the same reason the
# `test` recipe keeps its lane names literal — the walk reaches a name it can
# SEE, and a shell array element is not one.
#
# IT IS ALSO TWO-SIDED ABOUT ITSELF: the count of milestones it ran is asserted
# against the count of entries in the script's own table, so a milestone added
# to the script and not to this list fails here rather than passing silently —
# which is the same defect one level up.
editor-model-case-floors:
  #!/usr/bin/env bash
  set -uo pipefail
  failed=0
  ran=0
  deferred=0
  # MILESTONES WHOSE FLOOR NEEDS AN ARTEFACT THIS REPOSITORY DOES NOT CARRY.
  #
  # PLAT-39's suite reads the six frames under `src/tests/visual/captures/`,
  # which are GITIGNORED by PLAT-35's decision — a committed frame would pin
  # whichever run produced it, and five of six frames differ between runs. The
  # capture step that writes them (`plat35-capture-electron`, via `test-e2e`)
  # is NOT wired into any workflow, so in CI the frames are never produced at
  # all. Running PLAT-39 unconditionally here would fail every CI run for a
  # missing prerequisite rather than for a missing case.
  #
  # THIS IS A DECLARED DEFERRAL, NOT A SKIP, and the difference is the three
  # rules below:
  #   1. only a milestone on this list may defer — anything else that cannot
  #      run is a failure;
  #   2. a deferral is PRINTED, with the reason and the remedy;
  #   3. deferrals are COUNTED, and the two-way count against the script's
  #      table includes them, so a milestone cannot vanish by deferring.
  # A milestone that deferred while its prerequisite was PRESENT would be a
  # silent pass, so presence is tested rather than assumed.
  # PLAT-39's floor counts the LIVE, pixel-reading suite. Its portable half
  # (`plat39-record-gate`) asserts the committed record and runs everywhere,
  # including CI — so the milestone is not unasserted when this defers, it is
  # asserted more weakly, which the deferral message says.
  corpus_dependent() { case "$1" in PLAT-39) return 0 ;; *) return 1 ;; esac; }
  corpus_present() { [ -d src/tests/visual/captures/electron ] && \
    [ "$(find src/tests/visual/captures/electron -name '*.png' | wc -l)" -ge 6 ]; }
  for m in PLAT-24 PLAT-25 PLAT-26 PLAT-27 PLAT-28 PLAT-29 PLAT-30 PLAT-31 PLAT-32 PLAT-33 PLAT-34 PLAT-35 PLAT-36 PLAT-37 PLAT-38 PLAT-39 PLAT-40 PLAT-41 PLAT-42 PLAT-43 PLAT-44; do
    echo "=== ${m} ==="
    if corpus_dependent "${m}" && ! corpus_present; then
      echo "DEFERRED: ${m}'s floor reads src/tests/visual/captures/electron/,"
      echo "          which is gitignored and absent here. This is declared, not"
      echo "          silent: it is counted below and the milestone is named."
      echo "          The PORTABLE half still runs: just plat39-record-gate"
      echo "          Remedy for the pixel half: just plat35-capture-electron"
      deferred=$((deferred + 1))
      continue
    fi
    if bash ci/test/editor-model-case-floor.sh "${m}"; then
      ran=$((ran + 1))
    else
      echo "FAIL: ${m}'s counted target did not hold"
      failed=$((failed + 1))
    fi
  done
  # The script's own table is the oracle for this list. `grep` for the `case`
  # labels rather than for the usage comment, because a comment is prose.
  known="$(grep -cE '^PLAT-[0-9]+\)$' ci/test/editor-model-case-floor.sh)"
  echo "milestones gated: $((ran + failed)); deferred: ${deferred}; entries in the gate's table: ${known}"
  if [ "$((ran + failed + deferred))" -ne "${known}" ]; then
    echo "FAIL: this recipe accounts for $((ran + failed + deferred)) milestones and"
    echo "      ci/test/editor-model-case-floor.sh has a table entry for ${known}."
    echo "      A milestone with an entry and no caller is the exact defect this"
    echo "      recipe exists to have stopped."
    exit 1
  fi
  # THE THIRD EQUALITY: every milestone that PUBLISHES a floor has an entry in
  # the gate's table, and every entry is a published floor. The count above
  # catches a milestone added to one of the recipe and the table; it cannot
  # catch one added to NEITHER — PLAT-36's `FLOOR:` line sat unread for a
  # whole milestone that way. So the set of `FLOOR: <n> cases` lines in the
  # milestone file, keyed by the `** PLAT-<n>:` heading above each, is
  # compared with the table's `case` labels, both directions. An empty
  # published set is a refusal: a parse that found nothing would satisfy the
  # comparison (§4).
  spec="$(sed -n 's/^SPEC_REL="\(.*\)"$/\1/p' ci/test/editor-model-case-floor.sh)"
  if [ ! -f "${spec}" ]; then
    echo "FAIL: the milestone file the gate reads (${spec:-<unset>}) is absent"
    exit 1
  fi
  published="$(awk '/^\*\* PLAT-[0-9]+:/ { h = $2; sub(/:$/, "", h) }
                    /^[ \t]*FLOOR: [0-9]+ cases/ { print h }' "${spec}" | sort -u)"
  tabled="$(grep -oE '^PLAT-[0-9]+\)$' ci/test/editor-model-case-floor.sh | tr -d ')' | sort -u)"
  if [ -z "${published}" ]; then
    echo "FAIL: no \`FLOOR: <n> cases\` line was found in ${spec}"
    exit 1
  fi
  unGated="$(comm -23 <(echo "${published}") <(echo "${tabled}") | tr '\n' ' ')"
  unPublished="$(comm -13 <(echo "${published}") <(echo "${tabled}") | tr '\n' ' ')"
  echo "floors published: $(echo "${published}" | wc -l); entries in the gate's table: $(echo "${tabled}" | wc -l)"
  if [ -n "${unGated// /}" ] || [ -n "${unPublished// /}" ]; then
    [ -n "${unGated// /}" ] && echo "FAIL: a published floor with no gate entry: ${unGated}"
    [ -n "${unPublished// /}" ] && echo "FAIL: a gate entry with no published floor: ${unPublished}"
    exit 1
  fi
  if [ "${failed}" -ne 0 ]; then
    echo "FAIL: ${failed} milestone(s) below their published floor"
    exit 1
  fi
  if [ "${deferred}" -ne 0 ]; then
    echo "OK: ${ran} milestones meet the floors published in codetracer-specs;"
    echo "    ${deferred} deferred for a named, absent prerequisite (see above)."
  else
    echo "OK: ${ran} milestones meet the floors published in codetracer-specs."
  fi

# PLAT-29's VERIFICATION GATE: the editor model's transitive import closure
# contains no async, no I/O, no process, no socket and no clock.
#
# Also run by `ci/lint/nim.sh`, beside the two other consumers of the same
# import extractor. This recipe exists so a developer can run it alone, in the
# second or so it takes, rather than through a twenty-step lint.
test-editor-import-closure:
  bash ci/test/editor-import-closure.sh

# Performance + E2E Coverage campaign benchmarks (P2 / P3 / P4).
#
# Each target builds + drives the `ct-bench` CLI from
# `src/codetracer-bench/`. The full bench runs against real recorders
# on PATH; when a recorder is missing the bench skips it narrowly and
# reports the missing dependency in the trailing log.
#
# Output lands in `src/codetracer-bench/target/codetracer-bench/<bench>/`.

# P2 — omniscient-DB on-disk size per language.
bench-omniscient-db-size *args:
  cd src/codetracer-bench && cargo run --release --bin ct-bench -- omniscient-db-size {{args}}

# P3 — slice generation speed + concurrent processing speedup.
bench-slice-prep-speed *args:
  cd src/codetracer-bench && cargo run --release --bin ct-bench -- slice-prep-speed {{args}}

# Native MCR/RR omniscient-prep timing.
bench-native-omniscient-timing *args:
  cd src/codetracer-bench && cargo run --release --bin ct-bench -- native-omniscient-timing {{args}}

# P4 — GUI-feature latency matrix.
bench-gui-ops *args:
  cd src/codetracer-bench && cargo run --release --bin ct-bench -- gui-ops {{args}}

# ─── cross-repo sibling builds ──────────────────────────────────────────────
# Per metacraft-dev-guidelines/policies/cross-repo-builds.md: consumer
# recipes invoke ensure-* prerequisites which build sibling artefacts on
# demand via the sibling's own ``just`` target. Three-way fallback —
# reprobuild → direnv → DIY — keeps Nix/Windows/cached environments on
# the same code path. ``CT_<NAME>_SIBLING`` env vars are set by
# codetracer/.envrc (Nix) or metacraft/env.ps1 (Windows DIY).

# Build ct-mcr (= ct_cli.exe on Windows) from the sibling
# codetracer-native-recorder checkout.
ensure-ct-mcr:
    #!/usr/bin/env bash
    set -euo pipefail
    if [ -z "${CT_CODETRACER_NATIVE_RECORDER_SIBLING:-}" ]; then
        echo "SKIP: codetracer-native-recorder sibling not detected (set CT_CODETRACER_NATIVE_RECORDER_SIBLING or check it out at \$METACRAFT_ROOT/codetracer-native-recorder)" >&2
        exit 0
    fi
    sibling="$CT_CODETRACER_NATIVE_RECORDER_SIBLING"
    # The recorder's build compiles a crate of codetracer-native-backend, and one
    # of that repository's crates comes from a private git repository: see
    # ensure-ct-native-replay for why cargo has to ask the git program.
    export CARGO_NET_GIT_FETCH_WITH_CLI="${CARGO_NET_GIT_FETCH_WITH_CLI:-true}"
    # One line in the output, whatever the build prints.
    quietly="$PWD/ci/lib/build-quietly.sh"
    # The recorder's own ``just build-ct-mcr`` is the build, on every
    # platform. There is no reprobuild target called ``ct-mcr``: ``repro
    # build ct-mcr`` fails with ``unknown_target``, so it cannot be the
    # first choice whenever ``repro`` happens to be on PATH.
    if [ "${OS:-}" = "Windows_NT" ]; then
        # Windows DIY: no Nix dev shell, invoke the sibling's
        # Windows-specific build target directly. env.ps1 has already
        # populated nim + MSVC into the current shell, so the sibling's
        # nimble/MSBuild calls can run in-place. Check this branch
        # BEFORE direnv: direnv on Windows DIY would try to enter the
        # sibling's Nix dev shell, which isn't viable.
        cd "$sibling" && "$quietly" ct-mcr just build-ct-mcr-windows
    elif command -v direnv >/dev/null 2>&1 && [ -f "$sibling/.envrc" ]; then
        direnv allow "$sibling"
        "$quietly" ct-mcr repro exec "$sibling" -- just -f "$sibling/Justfile" build-ct-mcr
    else
        cd "$sibling" && "$quietly" ct-mcr just build-ct-mcr
    fi

# Build ct-native-replay from the sibling codetracer-native-backend
# checkout.
#
# Unlike ``ensure-ct-mcr``, this recipe does NOT route through
# ``repro build``: codetracer-native-backend is a plain cargo project
# with no reprobuild project file, so ``repro build ct-native-replay``
# fails with "build target module not found: ct-native-replay.nim".
# Per cross-repo-builds.md, build the sibling via ITS OWN canonical
# ``just`` target instead.
#
# Target selection (the backend's justfile defines these):
#   * macOS  -> ``build-mcr``  (provisions LLVM_CONFIG / LLDB_LIB_PATH
#               from nix, runs ``cargo build``, then ``fix-lldb-rpath``
#               + ``sign-macos-binary`` so ct-native-replay can load
#               liblldb via @rpath and spawn dyld-interposed tools).
#   * Linux  -> ``build``      (plain ``cargo build``; lldb-sys links
#               against the nix liblldb directly, no rpath rewrite or
#               codesign needed).
# Both land the binary at ``$sibling/target/debug/ct-native-replay``.
#
# The Nix build runs through ``nix develop '.?submodules=1'`` rather than
# ``direnv exec`` -- mirroring ``build-once`` above for ct-mcr. The
# backend's ``flake.nix`` shellHook is what creates the runtime
# ``target/debug/liblldb.dylib`` symlink and exports
# ``CT_NATIVE_REPLAY_RPATH`` (baked into the binary by ``build.rs`` so
# ``@rpath/liblldb.dylib`` resolves at run time). ``direnv exec`` on the
# sibling can silently fall back to a hookless environment when the
# sibling's flake-override plugin or path inputs are out of sync, which
# yields a binary with no liblldb RPATH that aborts when a child
# ct-native-replay process is spawned. ``nix develop`` evaluates the
# devShell directly and always runs the shellHook.
ensure-ct-native-replay:
    #!/usr/bin/env bash
    set -euo pipefail
    if [ -z "${CT_CODETRACER_NATIVE_BACKEND_SIBLING:-}" ]; then
        echo "SKIP: codetracer-native-backend sibling not detected (set CT_CODETRACER_NATIVE_BACKEND_SIBLING or check it out at \$METACRAFT_ROOT/codetracer-native-backend)" >&2
        exit 0
    fi
    sibling="$CT_CODETRACER_NATIVE_BACKEND_SIBLING"
    # One of the backend's crates comes from a private git repository. A CI
    # job's login is a credential helper in git's environment settings, which
    # only the git program reads; cargo's own client doesn't.
    export CARGO_NET_GIT_FETCH_WITH_CLI="${CARGO_NET_GIT_FETCH_WITH_CLI:-true}"
    # One line in the output, whatever the build prints.
    quietly="$PWD/ci/lib/build-quietly.sh"
    # Pick the backend just target that produces a working
    # ct-native-replay on this platform (see recipe header).
    case "$(uname -s)" in
        Darwin) backend_target=build-mcr ;;
        *)      backend_target=build ;;
    esac
    # On macOS the liblldb runtime wiring (the ``target/debug/liblldb.dylib``
    # symlink + the ``CT_NATIVE_REPLAY_RPATH`` that build.rs bakes into the
    # binary so a *child* ct-native-replay can load liblldb under SIP) is
    # normally done by the backend's flake shellHook. We provision it here
    # too so the build is correct even when the sibling's dev shell is
    # entered hookless (e.g. its workspace flake.lock can't evaluate under
    # a dirty checkout). MCR's GDB-RSP client needs Apple's Xcode LLDB at
    # run time, with the Nix liblldb dir kept on RPATH for the compile-time
    # symbols. This mirrors codetracer-native-backend/nix/shells/main.nix.
    if [ "$(uname -s)" = "Darwin" ]; then
        mkdir -p "$sibling/target/debug"
        apple_lldb="/Applications/Xcode.app/Contents/SharedFrameworks/LLDB.framework/Versions/A/LLDB"
        if [ -f "$apple_lldb" ]; then
            ln -sf "$apple_lldb" "$sibling/target/debug/liblldb.dylib"
        elif [ -n "${LLDB_LIB_PATH:-}" ] && [ -e "${LLDB_LIB_PATH%/}/liblldb.dylib" ]; then
            ln -sf "${LLDB_LIB_PATH%/}/liblldb.dylib" "$sibling/target/debug/liblldb.dylib"
        fi
        nix_lldb_dir="${LLDB_LIB_PATH:-}"
        if [ -z "$nix_lldb_dir" ] && command -v nix >/dev/null 2>&1; then
            nix_lldb_dir="$(nix build --no-link --print-out-paths nixpkgs#lldb 2>/dev/null)/lib" || nix_lldb_dir=""
        fi
        export CT_NATIVE_REPLAY_RPATH="$sibling/target/debug/:${nix_lldb_dir:+$nix_lldb_dir}"
    fi
    if [ "${OS:-}" = "Windows_NT" ]; then
        # Windows DIY: short-circuit before nix (see ensure-ct-mcr for
        # rationale). cargo must be on PATH (rustup-init or equivalent)
        # for this branch to succeed; env.ps1 does NOT provision rust
        # today. The recipe still wires correctly; a missing cargo
        # surfaces a clear "command not found" rather than a silent skip.
        cd "$sibling" && "$quietly" ct-native-replay just build
    elif command -v nix >/dev/null 2>&1 && [ -f "$sibling/flake.nix" ] && \
         ( ( cd "$sibling" && nix develop '.?submodules=1' --command true >/dev/null 2>&1 ) || \
           ( cd "$sibling" && nix develop '.' --command true >/dev/null 2>&1 ) ); then
        # Preferred path (CI + clean dev checkouts): build inside the
        # sibling's own Nix dev shell so its pinned LLVM/LLDB toolchain is
        # used and its shellHook runs. This is exactly the backend's own CI
        # invocation (``nix develop .?submodules=1 --command just build``).
        # ``cd "$sibling"`` + local ``.`` flake ref honours the dirty
        # working tree; the ``nix develop ... true`` guard above confirms
        # the devShell actually evaluates before we commit to this branch
        # (the sibling's ``path:libs/...`` flake inputs can fail to lock
        # under a dirty workspace checkout). ``unset`` clears the C/C++
        # compiler env leaking from the codetracer shell so the sibling
        # toolchain owns it.
        #
        # LLVM_CONFIG / LLDB_LIB_PATH / LLDB_ADDITIONAL_INCLUDE_DIRS are
        # deliberately NOT unset here, and they used to be. Measured in the
        # sibling's shell rather than assumed:
        #
        #   * LLVM_CONFIG and LLDB_LIB_PATH are exported UNCONDITIONALLY by
        #     the sibling's shellHook (its nix/shells/main.nix), so by the
        #     time this bash runs the hook has already replaced whatever
        #     leaked in -- entering the shell with both set to ``/bogus``
        #     yields the two nixpkgs store paths. Unsetting them therefore
        #     discards the sibling's OWN values, never the leaked ones.
        #   * LLDB_ADDITIONAL_INCLUDE_DIRS is not exported by that hook at
        #     all; only the sibling's macOS-only ``build-mcr`` recipe
        #     derives it, and only when it is empty. Unsetting it here can
        #     at best cost that recipe an extra ``nix build``.
        #
        # And the premise the old unset rested on does not hold either: the
        # codetracer dev shell sets none of the three (it sets CC/CXX), so
        # there was nothing of ours to clear.
        #
        # Dropping the sibling's LLDB paths was harmless on macOS, where
        # ``backend_target`` is ``build-mcr`` and that recipe re-provisions
        # each var via ``nix build`` when unset. On Linux ``backend_target``
        # is ``build`` -- a bare ``cargo build`` with no provisioning -- so
        # lldb-sys's build script failed with "unable to locate shared
        # library of liblldb" and ``just test-mcr-dap-flow`` could never
        # reach the flow tests.
        backend_flake_ref='.?submodules=1'
        if ! ( cd "$sibling" && nix develop "$backend_flake_ref" --command true >/dev/null 2>&1 ); then
            backend_flake_ref='.'
        fi
        # ``bash -c``, not ``bash -lc``: a login shell rebuilds PATH from the
        # login profile and drops the dev shell's entries, so on a CI runner
        # neither ``just`` nor the shell's ``cargo`` was found ("command not
        # found", exit 127). The ``just`` running this recipe is passed by
        # absolute path, since the backend's shell ships none of its own.
        just_bin="$(command -v just)"
        # A GC root for the backend's shell while it builds (CI sets
        # CT_GCROOT_DIR; see provision-repro-lock-siblings).
        gcroot=()
        [ -n "${CT_GCROOT_DIR:-}" ] && gcroot=(--profile "${CT_GCROOT_DIR}/codetracer-native-backend-shell")
        ( cd "$sibling" && "$quietly" ct-native-replay nix develop "$backend_flake_ref" ${gcroot[@]+"${gcroot[@]}"} --command bash -c \
            "unset CXXFLAGS CC CXX; '$just_bin' $backend_target" )
    elif command -v just >/dev/null 2>&1; then
        # Fallback: the sibling dev shell could not be evaluated, but we are
        # already inside the codetracer Nix dev shell which provides cargo +
        # LLVM/LLDB. ``build-mcr`` itself provisions LLVM_CONFIG/LLDB_LIB_PATH
        # via ``nix build`` when unset, and the macOS block above has already
        # set CT_NATIVE_REPLAY_RPATH + the liblldb symlink so the resulting
        # binary is runtime-loadable. (On Linux ``build`` links liblldb
        # directly; no extra wiring needed.)
        ( cd "$sibling" && "$quietly" ct-native-replay just "$backend_target" )
    else
        cd "$sibling" && "$quietly" ct-native-replay cargo build --bin ct-native-replay
    fi

# Run the DAP-flow integration tests (Ada / C / C++ / D / Fortran / Go /
# Pascal / Nim / Rust) under
# ``src/db-backend/tests/*_mcr_streaming_flow_test.rs``, and
# ``mcr_streaming_unified_reader_test.rs``, which reads a real ct-mcr
# recording through the unified follow reader and needs the same two
# binaries, and the MCR call-trace jump tests of
# ``native_calltrace_jump_test.rs`` (its ``c_mcr_`` tests; its rr ones run in
# rr-backend-tests through run-cross-repo-tests.sh's ``calltrace-jump-rr``).
#
# The ``ensure-*`` prerequisites build the sibling binaries; this recipe
# then makes them discoverable to the Rust tests:
#   * ``test_harness::find_ct_mcr()`` (behind ``is_mcr_available()``)
#     takes CODETRACER_CT_MCR_CMD or ``ct-mcr`` / ``ct_cli`` on PATH, and
#     when either names the workspace sibling's own ct_cli it refreshes it
#     with ``scripts/build-siblings.sh --only codetracer-native-recorder/ct-mcr``
#     (a stamp check after ``ensure-ct-mcr``). The ``ct-mcr`` symlink below
#     is for the backend-manager tests and other callers that look the
#     binary up by that name.
#   * ``test_harness::find_ct_native_replay()`` honours CT_NATIVE_REPLAY_PATH
#     first, then PATH, then ``../../codetracer-native-backend/target/
#     debug``; we export the explicit path so the right binary is used.
# Tests whose language compiler is absent honest-SKIP (``SKIPPED:`` line)
# rather than failing.
#
# Then the backend-manager tests that record with ct-mcr
# (real_recording_integration's goto_geid test, meta_dat_real_mcr_recording's
# recording test): the entries ci/test/non-gui-not-provided.linux.txt names
# for mcr-dap-flow, selected from that list with
# ``ci/lib/not-provided-filter.sh --lane mcr-dap-flow`` -- the same lines the
# non-gui lane excludes them by, so the two cannot drift apart. They find
# ct-mcr through CODETRACER_CT_MCR_CMD, ct-native-replay through
# CT_NATIVE_REPLAY_PATH, and replay-server through ``find_db_backend()``,
# which looks first in the test binary's target directory and then in
# ``src/db-backend/target/debug``; the db-backend ``cargo test`` above builds
# exactly that debug replay-server, and the run below is debug too. A
# missing prerequisite FAILS them (their "Prerequisite policy"), and the run
# is refused when it ran fewer tests than the filterset selected.
test-mcr-dap-flow: ensure-ct-mcr ensure-ct-native-replay
    #!/usr/bin/env bash
    set -euo pipefail
    # Resolve the sibling binaries built by the ensure-* prerequisites.
    if [ -n "${CT_CODETRACER_NATIVE_BACKEND_SIBLING:-}" ]; then
        native_backend="$CT_CODETRACER_NATIVE_BACKEND_SIBLING"
    else
        native_backend="$(cd "$(git rev-parse --show-toplevel)/../codetracer-native-backend" 2>/dev/null && pwd || true)"
    fi
    if [ -n "${CT_CODETRACER_NATIVE_RECORDER_SIBLING:-}" ]; then
        native_recorder="$CT_CODETRACER_NATIVE_RECORDER_SIBLING"
    else
        native_recorder="$(cd "$(git rev-parse --show-toplevel)/../codetracer-native-recorder" 2>/dev/null && pwd || true)"
    fi

    replay="${native_backend:-}/target/debug/ct-native-replay${EXE_SUFFIX:-}"
    # Prefer the debug-symbol ct_cli build on macOS (ct_cli-debug); fall
    # back to the plain ct_cli on Linux / Windows.
    ct_mcr=""
    for cand in "${native_recorder:-}/ct_cli/ct_cli-debug" "${native_recorder:-}/ct_cli/ct_cli"; do
        if [ -x "$cand" ]; then ct_mcr="$cand"; break; fi
    done

    # If a sibling binary is genuinely absent (ensure-* SKIP'd), the Rust
    # tests detect the missing tool and emit SKIPPED lines themselves; we
    # still run cargo so that signal is visible (per cross-repo-builds.md).
    extra_path=""
    if [ -n "$ct_mcr" ]; then
        mcr_dir="$(mktemp -d "${TMPDIR:-/tmp}/ct-mcr-path.XXXXXX")"
        ln -sf "$ct_mcr" "$mcr_dir/ct-mcr"
        extra_path="$mcr_dir:"
        export CODETRACER_CT_MCR_CMD="$ct_mcr"
    fi
    if [ -x "$replay" ]; then
        export CT_NATIVE_REPLAY_PATH="$replay"
        export CT_NATIVE_REPLAY_BIN="$replay"
        export CODETRACER_CT_NATIVE_REPLAY_CMD="$replay"
        extra_path="$extra_path${native_backend}/target/debug:"
    fi
    export PATH="${extra_path}${PATH}"

    repo_root="$PWD"
    db_status=0
    ( cd src/db-backend && cargo test --no-fail-fast --test '*_mcr_streaming_flow_test' --test mcr_streaming_unified_reader_test ) || db_status=$?
    ( cd src/db-backend && cargo test --no-fail-fast --test native_calltrace_jump_test -- c_mcr_ ) || db_status=$?

    # backend-manager's ct-mcr tests (recipe header). Run even when the
    # db-backend tests failed, so one red run reports both; the recipe fails
    # if either did.
    bm_filter="$(bash ci/lib/not-provided-filter.sh --lane mcr-dap-flow \
      ci/test/non-gui-not-provided.linux.txt "$repo_root/src/backend-manager/tests")"
    # find_db_backend() takes the first replay-server it finds, so make sure
    # the one it reaches first is current rather than whatever an earlier
    # build left (the cargo test above built it; this is a no-op then).
    ( cd src/db-backend && cargo build --bin replay-server )
    # Every status below is checked by hand: this runs on the left of `||`,
    # where bash ignores `set -e`.
    bm_status=0
    (
      cd src/backend-manager || exit 1
      listing="$(cargo nextest list -E "$bm_filter" --message-format json)" || exit 1
      # What a plain run executes: filter-match "matches" (#[ignore] is a mismatch).
      selected="$(jq '[.["rust-suites"][].testcases[] | select(.["filter-match"].status == "matches")] | length' <<<"$listing")" || exit 1
      if [ "$selected" -eq 0 ]; then
        echo "error: the mcr-dap-flow filterset selects no backend-manager test: $bm_filter" >&2
        exit 1
      fi
      log="$(mktemp "${TMPDIR:-/tmp}/ct-mcr-bm-tests.XXXXXX")" || exit 1
      run_status=0
      env -u REAL_RECORDING_INTEGRATION_ALLOW_MISSING REQUIRE_REAL_RECORDINGS=1 \
        cargo nextest run --no-fail-fast -E "$bm_filter" 2>&1 | tee "$log" || run_status=$?
      ran="$(sed -nE 's/^ *Summary \[[^]]*\] +([0-9]+) tests? run:.*/\1/p' "$log" | tail -n 1)"
      rm -f "$log"
      [ "$run_status" -eq 0 ] || exit "$run_status"
      if [ "${ran:-0}" -ne "$selected" ]; then
        echo "error: $selected backend-manager test(s) selected but ${ran:-no} run" >&2
        exit 1
      fi
    ) || bm_status=$?
    [ "$db_status" -eq 0 ] && [ "$bm_status" -eq 0 ]

# PLAT-51: the real Electron app's share of the milestone and the reference
# the terminal and GPUI are measured against (no Timeline, the list panes'
# scrollbar scrubbers, the changed-value style) — writes
# `src/tests/visual/answers/plat51-desktop.electron.json`.
[positional-arguments]
plat51-capture-electron *args:
  bash scripts/plat51-capture-electron.sh "$@"

# PLAT-68 Phase B: the real Electron app's keys through the one router (F-keys
# once, letters and Enter in the read-only editor, Alt+E, Ctrl+B,
# Ctrl+Shift+B, the user's keybindings.json and its reload).
plat68-desktop-keys *args:
  bash scripts/plat68-desktop-keys.sh {{args}}

# Every script and recipe that starts its own Xvfb starts its clients only once
# the server answers (scripts/lib/own-xvfb.sh), and fails naming Xvfb when it
# never does: plat68-desktop-keys.sh run with stand-ins for the prefix and
# Playwright and a real, delayed Xvfb, plus a gate over every launch; seconds.
# See the header of scripts/test-own-xvfb.sh.
test-own-xvfb:
  bash scripts/test-own-xvfb.sh

# The installation dialog, its real page in real Electron windows: at the start,
# from a running window, asked for twice, closed and opened again; a minute.
# Starts its own Xvfb.
test-install-dialog-window:
  bash ci/test/install-dialog-window.sh

# The desktop's page rules (`src/frontend/index/page_policy.nim`), compiled, in
# real Electron windows: where a window can go and which requests reach a
# server, each case also without the rules; seconds. Starts its own Xvfb.
test-page-policy-window:
  bash ci/test/page-policy-window.sh

# The workspace trust dialog in real Electron windows (needs electron, Xvfb).
test-trust-dialog-window:
  bash ci/test/trust-dialog-window.sh

# Workspace trust under `ct host`: refused without asking (needs node).
test-trust-host:
  bash ci/test/trust-host.sh

# One keybindings.json read by the terminal (a real pty), GPUI (the window
# plan) and the desktop (the real Electron app) in one run: a rebound pane
# operation and a `-command` removal behave identically on all three.
plat68-one-keymap:
  bash ci/test/plat68-one-keymap-three-front-ends.sh

# Input-Routing-And-Keymaps.md IR-3, IR-5 and §5.1 on all three front-ends.
plat64-input-routing:
  bash ci/test/plat64-input-routing-three-front-ends.sh

# Published parity figures require two independent captures of each renderer.
# Raw capture recipes above produce diagnostics, not stable parity scalars.
[positional-arguments]
plat37-parity *args:
  bash ci/test/plat37-parity.sh "$@"

# Real-FLIP stability/refusal controls, independent of GUI permissions.
test-plat37-parity:
  bash ci/test/plat37-parity.sh --test
