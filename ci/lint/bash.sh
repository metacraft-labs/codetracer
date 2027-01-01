#!/usr/bin/env bash
#
# Shell lint stage — shellcheck over the scripts CI depends on, plus the two
# contract suites that are cheap enough to belong in a lint job.
#
# Every check runs through ci/lib/lint-steps.sh so that one run reports all of
# them. That is not a stylistic preference. This script used to be a flat
# `set -e` list whose first command was `shellcheck ci/**/*.sh`, and that
# command had been failing on a style finding — so the two suites at the bottom
# (89 assertions and 65 contracts) had never once executed in CI. They passed
# when anyone ran them by hand, which is exactly why nobody noticed.
#
# Cheap and always-runnable first: the static passes need nothing beyond the
# linter itself, and the suites need only a shell and git.

set -uo pipefail

# Without globstar, `ci/**/*.sh` is silently just `ci/*/*.sh` — it reads as
# "every script under ci/" and was in fact skipping ci/setup-rr-backend.sh, the
# one script that sits directly in ci/. Same family as the rest of this file: a
# check that looks broader than it is.
shopt -s globstar

cd "$(dirname "${BASH_SOURCE[0]}")/../.." || exit 1

# The pre-commit shellcheck hook runs without -x, so it cannot follow the
# source and reports SC1091; the source= directive above still tells the -x
# runs (ci/lint/bash.sh) where the library lives.
# shellcheck source=ci/lib/lint-steps.sh disable=SC1091
source ci/lib/lint-steps.sh

# Commit signing is off for every suite this harness runs.
#
# Many suites build throwaway repositories and commit into them. Those commits
# inherited the RUNNER's global git config, and a runner with
# `commit.gpgsign = true` but no matching secret key failed every one of them:
#
#   gpg: skipped "A9417A0B6297F790": No secret key
#   fatal: failed to write commit object          (exit 128)
#
# That took out 7 suites at once -- 73 signing failures in one lint-bash run --
# and lint-bash gates appimage-build and dmg-build, so no release artifact could
# be produced at all. A fixture repository's commits are never meant to be
# signed; whether they succeed must not depend on who the runner is.
#
# Overridden at COMMAND scope via GIT_CONFIG_COUNT, which outranks the global
# and local config files, rather than by replacing the global file with
# GIT_CONFIG_GLOBAL. Replacing it would also discard the `safe.directory` entry
# actions/checkout writes there, and every suite that runs git inside the CI
# checkout would then fail on "dubious ownership" instead. Only the two signing
# keys are touched; identity, safe.directory and URL rewrites are left alone.
#
# No suite run from here sets GIT_CONFIG_COUNT itself (the ones that assert on
# it -- visual-replay-private-cargo-preflight, origin-dap-gate -- are not run by
# this harness), and none asserts that signing happens.
export GIT_CONFIG_COUNT=2
export GIT_CONFIG_KEY_0=commit.gpgsign GIT_CONFIG_VALUE_0=false
export GIT_CONFIG_KEY_1=tag.gpgsign GIT_CONFIG_VALUE_1=false

# THE TOOLS THIS STAGE INVOKES, NAMED BEFORE ANYTHING RUNS.
#
# `devShells.lint` carries only what the lint stages actually call, which is
# what keeps this job away from the Cargo git closure of Sui and Solana. The
# risk that buys is a step silently losing a tool, so the stage says what it
# needs and fails BY NAME if the shell is missing it — rather than a contract
# suite dying three lines in on `node: command not found`, or skipping the half
# of itself that needed it and reporting OK.
#
# Derived from what these scripts INVOKE, not what they mention: this file
# names `cargo`, `nim` and `node` in prose and invokes none of them directly.
# `node` is here because tools/visual-review/deepreview-harness-test.sh runs it.
# `openssl` and `sha256sum` are here because
# `ci/test/stale-artefact-guards-test.sh` invokes both — the first to issue and
# inspect real certificates, the second to key a lockfile install. That suite
# exits 3 on a missing tool rather than skipping the section, so a shell without
# them has to fail by name here and not four steps later.
#
# `python3:yaml` IS A MODULE, NOT A COMMAND, AND THAT DISTINCTION COST A LANE.
# The derivation rule above is "commands in command position", which cannot see
# an `import`. `devShells.lint` therefore carried `python3` and not PyYAML,
# `ci/verdict/recorder-clone-implies-build.py` imports `yaml`, and the contract
# suite that drives it exited 1 with "PyYAML is not available; this suite cannot
# run" on every run -- failing this lane and skipping every build job behind it,
# while `command -v python3` said yes throughout. Requirements are declared here
# in the form `require-tools.sh` can actually check.
lint_step "tools this stage invokes are present" \
	bash ci/lib/require-tools.sh shellcheck bash just git python3 python3:yaml node awk diff sort comm timeout openssl sha256sum curl pre-commit prek direnv jq yq

# In parallel, a few files per shellcheck: with `external-sources=true` every
# script re-analyses what it sources, so single files take 10-30 s, and one
# serial invocation over all ~350 was the slowest step of the lane (349 s of
# a 26-minute run, 44444132651; 194 s serial and 62 s across 24 jobs on a
# workstation). xargs exits 123 when any invocation fails, so a finding still
# fails the step.
shellcheck_in_parallel() {
	printf '%s\0' "$@" | xargs -0 -P "$(nproc)" -n 4 shellcheck
}
lint_step "workflows: no 'secrets: inherit' (SEC-787)" \
	bash ci/test/no-secrets-inherit.sh

lint_step "shellcheck: CI scripts" \
	shellcheck_in_parallel ci/**/*.sh

# THE ONE DEFECT SHELLCHECK DOES NOT HAVE A CODE FOR, and this repository has
# now paid for it in both directions. `producer | grep -q PAT` under `pipefail`
# returns a SUCCESSFUL MATCH AS A FAILURE: `grep -q` exits on the first match,
# the producer takes EPIPE, and the pipeline adopts its 141. Whether it happens
# depends on whether the producer finished first, so it presents as flakiness.
#
# It made `ci/test/shell-gate-coverage.sh` report three unreachable gates on
# `dev` that were reachable, failing `lint-nim` and every build behind it; and
# it made `ci/test/noir-build-mutations.sh` report a RED baseline as green, so
# 27 mutation arms ran against a broken product while claiming coverage. It was
# fixed once, at one site out of roughly a hundred and thirty, and nothing
# stopped the next one being written — which is the whole argument for a lint
# rather than another fix.
#
# It runs first among the guards because it is the cheapest thing here (a git
# ls-files and a grep, no nix, no network, well under a second) and because a
# repository-wide textual rule is exactly what a reader wants to see resolved
# before anything expensive starts. Its own Step 0 runs the detector against a
# fixture carrying one of each shape and fails if any planted defect is missed
# or any correct form is flagged, so a green run is evidence the scan still
# works rather than evidence the regex still parses.
lint_step "contract suite: no producer is piped into 'grep -q' under pipefail" \
	bash ci/test/grep-q-pipefail-gate.sh

# THE SECOND DEFECT SHELLCHECK DOES NOT HAVE A CODE FOR, and this one has bitten
# twice in one night. A script assigns a common name, sources another script that
# assigns the SAME name at top level, and every later use silently resolves to
# the other script's value — a path that exists, a step that exits 0, and an
# artefact that is simply absent.
#
#   * `SCRIPT_DIR` (295f36835): `src/db-backend/build_wasm.sh` sources
#     `ct_emulator/export_build_env.sh` from the recorder repo. The stamping step
#     afterwards resolved to `/Users/zahary/m/dev/ci/lib/...` — one directory
#     ABOVE BOTH REPOSITORIES — and the build finished 0 with its freshness stamp
#     unwritten.
#   * `REPO_ROOT` (3c7b257ed): `ci/test/stale-artefact-guards-test.sh` sources
#     `ci/setup-rr-backend.sh`. Contained at runtime by a subshell, so it
#     surfaced only as nine FALSE SC2031s once `shopt -s globstar` above let the
#     linter see both files at once — failing this lane and dark-gating every
#     build artefact job for 13 runs.
#
#     (Worded that way on purpose: a comment line whose first word is the
#     linter's own name is parsed as a DIRECTIVE, and this paragraph reddened
#     `shellcheck: CI scripts` with SC1072/SC1073 while it was being written.)
#
# Both were fixed at the site. Neither fix stopped the next one, and the hazard
# was already written down in the stale-artefact suite's own header. The rule is
# on the SOURCED side because that side is small (sixteen files are ever sourced;
# eleven already leak nothing) and, decisively, CHECKABLE without knowing
# anything about a file's callers. Its Arm B covers the one thing Arm A cannot:
# a source into ANOTHER REPOSITORY, where no invariant of ours applies.
#
# Pure bash + awk + git over the committed tree, under a second. Its Step 0 runs
# the detector against fixtures carrying one of each shape — three real leaks and
# seven correct constructions — and refuses to report on the tree at all if any
# is misjudged, because a detector that has rotted into a no-op produces exactly
# the output of a clean repository.
lint_step "contract suite: a sourced script leaks only what it declares" \
	bash ci/test/sourced-var-collision-gate.sh

lint_step "shellcheck: AppImage scripts" \
	shellcheck appimage-scripts/*.sh

# scripts/resolve-sibling-rev.sh decides which sibling revisions
# ci/setup-rr-backend.sh and scripts/run-cross-repo-tests.sh build against,
# so a regression in it mispins cross-repo CI rather than failing visibly.
lint_step "shellcheck: sibling-revision resolver" \
	shellcheck -S warning \
	scripts/resolve-sibling-rev.sh \
	scripts/resolve-sibling-rev-test.sh

# Its contract suite is pure bash + git (no siblings, no network, no dev-shell
# dependencies beyond this shell), so it runs here rather than waiting for a job
# that needs the very pins it validates.
lint_step "contract suite: sibling-revision resolver" \
	bash scripts/resolve-sibling-rev-test.sh

# scripts/require-siblings.sh and scripts/require-runtime-assets.sh stand between
# `just build-once` and a build that cannot succeed. If they are broken, the
# build either dies for the wrong reason or stops reporting the right one, so
# lint them here -- the glob above only reaches ci/. They are the only place a
# missing sibling repo, or an asset missing from the output tree, is reported by
# name instead of surfacing minutes later as `cannot open file: <module>`,
# undefined `mcr*` symbols, or a `ct` that cannot start.
lint_step "shellcheck: build prerequisites checked before the build runs" \
	shellcheck \
	scripts/require-siblings.sh \
	scripts/require-runtime-assets.sh

# CodeTracer builds with Reprobuild only. This fails when a tup file, a
# tup helper script or a tup invocation is committed again, and its scratch
# repositories show it can find each of those. The products-parity test is the
# other half: its self-test (no build needed) runs here, and the check against a
# real build runs in the `dev-build` job, after the build.
lint_step "contract suite: no tup left (no_tup_left)" \
	bash ci/test/no-tup-left.sh
lint_step "contract suite: the products-parity check can fail (products_parity self-test)" \
	bash ci/test/products-parity.sh --self-test

# scripts/test-build-alignment.sh asserts that `just build` is `just build-once`
# plus watchers. It executes both scripts under recording stubs, so a break in
# the harness itself silently stops guarding issue #599 -- lint it here, and
# note that `just test` (ci/test/non-gui.sh) is what actually runs it.
lint_step "shellcheck: build-alignment harness ('just test' runs it)" \
	shellcheck scripts/test-build-alignment.sh

# `just test` -- the recipe the line above says runs the build-alignment harness
# -- is itself an aggregate over seven lanes, and until ci/lib/run-just-lanes.sh
# existed it was a `set -e` sequence that stopped at the first failing one. Six
# lanes, including that harness, went unrun and unreported whenever an earlier
# one broke. `test-bpf` was the same defect spelled as a dependency list.
#
# Executed here, and not only linted, for the reason the stale-artefact suite
# below is: an aggregate that has never been SEEN to report a second failure is
# indistinguishable from one that still hides it.
#
# It stubs `just` on PATH to control each lane's exit status. The real `just`
# is supplied by nix/shells/lint.nix for the argument-forwarding contract suite.
# The stub isolates this aggregate test from actual builds and test lanes:
# ci/lib/run-just-lanes.sh's whole interface to the outside is `just <lane>`,
# one argument and one exit status. So: no nix, no build, no network, seconds.
#
# One section of the suite does need a real `just` (it asserts what `just`
# itself does with a failing DEPENDENCY, which is why `test-bpf` could not stay
# a dependency list). The lint shell supplies it, so that section also runs here.
lint_step "contract suite: an aggregate runs every lane and names every failure" \
	bash ci/test/run-just-lanes-test.sh

# UD-0's visual-design-iteration harness. Neither `tools/` nor `scripts/docs/`
# is under ci/, so the glob at the top does not reach either; the harness and
# its contract suite are named here.
lint_step "shellcheck: DeepReview design-review harness" \
	shellcheck \
	scripts/docs/deep-review-capture-lib.sh \
	scripts/docs/capture-deep-review-screenshots.sh \
	tools/visual-review/capture-deepreview-views.sh \
	tools/visual-review/deepreview-review-prompt.sh \
	tools/visual-review/deepreview-harness-test.sh

# The suite is executed as well as linted for the same reason the
# sibling-revision resolver's is: it never launches Electron (it stubs `ct`,
# `node`, `Xvfb` and `xdotool` on PATH), so it costs seconds, and if it stops
# running, nothing else notices that a named view was dropped from the review
# matrix or that the design brief lost the expected-elements block a view
# depends on.
lint_step "contract suite: DeepReview design-review harness" \
	bash tools/visual-review/deepreview-harness-test.sh

# The web re-take's known-refusals list (`just ctf-p1b-web-captures
# --known-refusals`): an unlisted refusal still stops the re-take, a listed
# one does not, and a stale entry fails it. `tools/` is not under ci/, so the
# decision module is named here; the suite runs in seconds and needs only
# node.
lint_step "contract suite: the web re-take's known refusals" \
	bash ci/test/web-capture-known-refusals-test.sh

# THE STALE-CAPTURE SWEEP (GOAL #100). Scripts that decide whether an artefact
# may be reused, published or trusted by asking only whether a path EXISTS, when
# what they need is that it is CURRENT. `scripts/docs/` and `browser-replay/` are
# not under ci/, so the glob at the top reaches neither; `ci/setup-rr-backend.sh`
# it does reach, but only because of the `globstar` note above.
lint_step "shellcheck: stale-artefact guards" \
	shellcheck \
	scripts/docs/capture-visual-recording-screenshots.sh \
	scripts/docs/generate-webp-animations.sh \
	scripts/storybook-deps.sh \
	scripts/build-desktop-component.sh \
	scripts/developer-setup.sh \
	scripts/run-cross-repo-tests.sh \
	scripts/build-siblings.sh \
	browser-replay/setup-certs.sh \
	browser-replay/deploy-wasm.sh \
	browser-replay/build-dist.sh \
	browser-replay/tests/test_dist.sh \
	ci/test/stale-artefact-guards-test.sh

# `just test-frontend-units` captures this script's stdout as the
# session-manager path and relies on it failing, by name, when a tool the
# `cross-process-three-trace` recording needs cannot be built. It sits in
# scripts/, which the glob at the top does not reach.
lint_step "shellcheck: cross-process recording provisioning" \
	shellcheck scripts/provision-cross-process-recording.sh

# Executed here, and not only linted, for the reason the whole sweep exists: a
# freshness guard that has never been SEEN to refuse a stale artefact is
# indistinguishable from one that cannot. The suite stales a real binary, a real
# storybook corpus, a real git checkout, a real certificate and a real video
# directory in throwaway trees and asserts each guard says no. It needs bash,
# git, node, openssl and coreutils — no nix, no dev shell, no network, no
# Playwright and no Electron — so it belongs on this stock lint runner rather
# than behind any of the heavy lanes whose artefacts it is about.
lint_step "contract suite: existence is not freshness" \
	bash ci/test/stale-artefact-guards-test.sh

# The WebAssembly core's build hands emcc an EM_CACHE with no symlink in its
# path (ci/lib/em-cache.sh: emcc's /tmp default broke the system-library
# builds on macOS, where /tmp is a symlink). Bash and coreutils over stub
# emcc and nim, under a second, so it belongs on this stock runner.
lint_step "contract suite: the wasm core's EM_CACHE is a physical path" \
	bash ci/test/em-cache-physical-test.sh

# scripts/test-flake-pin-alignment.sh is the static guard on the `runquota` /
# `reprobuild` lockstep. It is not under ci/, so the glob at the top does not
# reach it.
lint_step "shellcheck: flake pin alignment guard" \
	shellcheck scripts/test-flake-pin-alignment.sh

# scripts/test-reprobuild-dependency-pins.sh is the static guard that this
# repo's repro.lock pins of reprobuild's own dependencies are not behind the
# pinned reprobuild's. Same reason: under scripts/, out of the glob's reach.
lint_step "shellcheck: reprobuild dependency pins guard" \
	shellcheck scripts/test-reprobuild-dependency-pins.sh

# scripts/check-reprobuild-matches-org-pin.sh holds flake.lock's `reprobuild`
# node, repro.lock and locks/*.lock at the organisation's pin
# (`pins/reprobuild.json` of metacraft-github-actions, at the revision
# flake.lock records). Its contract suite is bash, git and python3 over a
# local fixture repository, under a few seconds. The real-tree run reads the
# pin from the Nix store when the input is already there (nix is on PATH in
# this stage), and otherwise fetches that one revision with git.
#
# --require-on-dev is CI-only: it also requires the locked
# metacraft-github-actions revision to be on that repository's `dev` (it
# fetches dev's commit history with git), so a lock that points at a pin bump
# still under review fails here until the bump is promoted. The pre-commit /
# pre-push hook omits it and stays offline-capable.
lint_step "shellcheck: reprobuild org pin check" \
	shellcheck scripts/check-reprobuild-matches-org-pin.sh
lint_step "contract suite: reprobuild org pin check" \
	bash ci/test/reprobuild-org-pin-test.sh
lint_step "reprobuild is the organisation's pin, on metacraft-github-actions dev (flake.lock, repro.lock, locks/*.lock)" \
	bash scripts/check-reprobuild-matches-org-pin.sh --require-on-dev

# scripts/check-reprobuild-shell-is-pin-build.sh holds the `repro` the dev
# shells ship to the pin's own build: the `reprobuild` in devShells.default
# and devShells.ci must have the drvPath and outPath of the pin's
# `packages.<system>.<attrs.repro>`, and flake.lock may carry no `follows`
# from this flake into Reprobuild's inputs. The check above compares revs and
# narHashes, which a `follows` leaves untouched while it changes the binary.
# Its contract suite evaluates `path:` fixture flakes of plain derivations,
# about a second. The real-tree run evaluates both shells and the pin's
# Reprobuild, builds nothing, and needs the inputs those evaluations read.
lint_step "shellcheck: reprobuild shell is the pin's build check" \
	shellcheck scripts/check-reprobuild-shell-is-pin-build.sh
lint_step "contract suite: reprobuild shell is the pin's build check" \
	bash ci/test/reprobuild-shell-is-pin-build-test.sh
lint_step "the dev shells' repro is the organisation pin's own build (drvPath and outPath; no follows into reprobuild)" \
	bash scripts/check-reprobuild-shell-is-pin-build.sh

# scripts/test-pinned-repro-sibling-recipes.sh runs the pinned reprobuild's
# `repro` over the sibling recipes codetracer's build enters with `repro exec`.
# Same reason: under scripts/, out of the glob's reach.
lint_step "shellcheck: pinned repro sibling recipes guard" \
	shellcheck scripts/test-pinned-repro-sibling-recipes.sh

# scripts/test-reprobuild-catalog-coverage.sh is the static guard on the pair
# `repro.nim` `uses:` list / pinned `reprobuild-packages` catalog. Same reason:
# it is under scripts/, which the glob does not reach.
lint_step "shellcheck: reprobuild catalog coverage guard" \
	shellcheck scripts/test-reprobuild-catalog-coverage.sh

# CTUI-0's grammar-archive builder. Not under ci/, so the glob does not reach
# it, and it is the FIRST thing `just tui-prereqs`, `just build-tui` and
# `just test-tui` all run — a shell defect in it presents as a link error
# naming a tree-sitter path, several minutes into a Nim compile, which is the
# single worst place in the TUI's build for a diagnosis to arrive.
lint_step "shellcheck: TUI grammar-archive builder" \
	shellcheck scripts/build-tui-grammars.sh

# scripts/test-flake-lock-node-dates.sh is the network-free half of the
# flake.lock metadata question: it reads the true commit date of a locked `rev`
# out of the workspace sibling that already has the object, so it can run in
# `just test` and in the pre-push gate instead of waiting for the lane below
# that has to ask GitHub. Not under ci/, so the glob at the top does not reach
# it either.
lint_step "shellcheck: flake lock node dates guard" \
	shellcheck scripts/test-flake-lock-node-dates.sh

# scripts/test-sibling-cargo-locks.sh is the trace-format pin / Cargo.lock
# coherence guard `just test` runs. Not under ci/, so the glob at the top does
# not reach it. Its contract suite (ci/test/sibling-cargo-locks-test.sh) IS
# under the glob and is shellchecked there, but it does not RUN here: it drives
# real cargo, which the lint shell does not provide, so it runs in the
# `test-sibling-cargo-locks` recipe instead.
lint_step "shellcheck: sibling cargo locks guard" \
	shellcheck scripts/test-sibling-cargo-locks.sh

# The guard above only protects a branch whose CI runs it. It ran inside `just
# test` alone, which no push to `agents` triggers, and a stale lock landed
# there. `.github/workflows/sibling-cargo-locks.yml` runs it on `agents` too;
# this suite holds that workflow to the branch, the files that can make a lock
# stale, and STRICT. Pure bash + python3 over the live workflow files.
lint_step "contract suite: the sibling Cargo.lock guard runs on agents" \
	bash ci/test/sibling-cargo-locks-workflow-test.sh

# GitHub refuses a workflow file of 512,000 bytes or more, and the refusal shows
# only on the run page: every push starts a run that fails at once and runs no
# job (codetracer.yml at 513,291 bytes, 2026-11-14).
lint_step "workflow files stay under GitHub's size limit" \
	bash ci/test/workflow-file-size-test.sh

lint_step "third-party actions are named by their full commits" \
	bash ci/test/action-pins-test.sh

lint_step "every App token names its repositories and only reads" \
	bash ci/test/app-token-scope-test.sh

lint_step "the shared build products hold no path into a quiet checkout" \
	bash ci/test/public-products-test.sh

lint_step "a prefetch of the flake inputs is not repeated for 404s alone" \
	bash ci/test/prefetch-flake-inputs-test.sh

lint_step "the Nim source is fetched from GitHub before the first build" \
	bash ci/test/fetch-nim-source-test.sh

# A CI job runs a scenario lane in shards (SCENARIO_LANE_SHARD); the shards
# must cover the lane exactly, or a scenario silently stops running.
lint_step "scenario lane shards cover their lane exactly" \
	bash ci/test/scenario-lane-shard-test.sh

# The scenario runner and backends are built only from the sibling revisions
# the test lock pins: an off-pin DemoVideoScript killed rr's replays at random.
lint_step "scenario programs are built only from pinned siblings" \
	bash ci/test/scenarios-sibling-pin-test.sh

# The TUI job runs the Nim test lanes in shards (NIM_TEST_LANE_SHARD); the
# shards must cover each lane exactly, or a suite silently stops running.
lint_step "Nim test lane shards cover their lane exactly" \
	bash ci/test/nim-test-lane-shard-test.sh

# The TUI shard whose scenario slice uses the visual-recording stage builds the
# visual replay player; the slice decides it, not a shard number.
lint_step "a visual-recording scenario lands on a shard that builds the player" \
	bash ci/test/scenario-slice-uses-stage-test.sh

# So does the shard whose Nim slice holds a Visual Replay suite (one importing
# fixtures/visual_fixture), and before its Nim lanes run: without the player
# those suites skipped every case in CI (shards 2/8 and 8/8, run 45471393785).
lint_step "a Visual Replay Nim suite runs on a shard that has the player first" \
	bash ci/test/nim-shard-uses-visual-fixture-test.sh

# A scenario-lanes leg builds the HCR demo and the blockchain recorders only
# when its shard needs them; every scenario that needs one must be on such a shard.
lint_step "an HCR or blockchain scenario lands on a shard that builds what it needs" \
	bash ci/test/scenario-lane-needs-test.sh

# A git fetch late in a job gets a recently minted token: the refresher renews
# by age and on request, and the credential helper asks before handing out an
# old one.
lint_step "a late git fetch gets a freshly minted GitHub token" \
	bash ci/test/github-token-freshness-test.sh

# In a job that registers the credential helper, a github.com extraHeader is
# blanked so the helper answers; the control reproduces the stale-header
# failure against a local git server.
lint_step "a stale extraHeader cannot outlive its token" \
	bash ci/test/git-credential-header-test.sh

# A refresh rewrites the token inside the NIX_CONFIG that later steps get.
lint_step "a token refresh reaches NIX_CONFIG" \
	bash ci/test/refresh-token-nix-config-test.sh

# setup-nix stores the token where that refresh, Nix and git look for it.
lint_step "setup-nix stores the GitHub token for Nix and git" \
	python3 ci/test/setup-nix-github-token-test.py
lint_step "shellcheck: setup-nix stores the GitHub token" \
	shellcheck .github/actions/setup-nix/store-github-token.sh

# A job pushes what it built to the cache, from dev and agents only, and never
# fails for it.
lint_step "a build job pushes its closure, best effort, from dev and agents" \
	bash ci/test/push-built-closure-test.sh

# Without an upload login the cache-push job ends before it sets anything up,
# or on dev builds and uploads nothing.
lint_step "cache-push without an upload login skips its work, or only builds on dev" \
	bash ci/test/cache-push-login-test.sh

# The TUI and GPUI shards sample their top processes by RSS and upload the log
# when they fail, so an OOM kill at the runner's cap names its culprit.
lint_step "a shard that fails uploads what held its memory" \
	bash ci/test/memory-sampler-test.sh

# A container with little memory builds the dev shell one package at a time.
lint_step "a dev shell is built within the container's memory" \
	bash ci/test/realise-within-memory-test.sh

# On a CI runner the dev shell re-anchors Repro hooks an older pinned build
# wrote into a persistent runner's checkout; on a workstation it does not.
lint_step "a CI dev shell re-anchors hooks another Repro build wrote" \
	bash ci/test/ci-hooks-re-anchor-test.sh

# A linked worktree's dev shell checks the hooks it shares with its main
# checkout and never rewrites them; only the main checkout (or an explicit
# CT_REPRO_HOOKS_WRITE=1) does.
lint_step "a linked worktree's dev shell never rewrites the shared Repro hooks" \
	bash ci/test/repro-hooks-worktree-check-test.sh

# When the pinned `repro hooks ensure` refuses hooks another Repro build wrote,
# the dev shell's error names both builds and the commands that reconcile them.
lint_step "a refused foreign Repro hook names both builds and the remedy" \
	bash ci/test/repro-hooks-foreign-refusal-test.sh

# codetracer-native-backend's submodules are checked out, with the job's
# credentials, before the visual replay Git policy applies to a Nix fetch of it.
lint_step "native-backend's submodules are checked out before the visual replay policy" \
	bash ci/test/native-backend-submodules-test.sh

# A build of the replay and recording tools is reported in one line; what the
# compiler prints goes to a file.
lint_step "the replay and recording tools' builds are reported in one line" \
	bash ci/test/build-quietly-test.sh

# A command that hangs is ended, and the log says what it was waiting for.
lint_step "a command that has gone quiet is ended and its processes are named" \
	bash ci/test/stop-when-quiet-test.sh

# A job that builds this repository's Rust crates clears their target folders
# after its checkout and as its last step.
lint_step "the jobs clear the build folders they fill" \
	bash ci/test/clear-build-folders-test.sh

# A short ct-build products download is caught before extraction and
# downloaded again, rather than failing the shard in tar.
lint_step "a short ct-build products download is retried" \
	bash ci/test/unpack-ct-build-products-test.sh

lint_step "the Windows bootstrap cannot open the PowerShell debugger" \
	bash ci/test/windows-debugger-guard-test.sh

lint_step "a filtered dispatch runs the jobs and legs it names" \
	bash ci/test/ci-job-select-test.sh

# Every job that hands trace-format-nim codetracer's libraries lists
# libs/nim-result last, so `import results` is not stew's legacy copy.
lint_step "trace-format-nim builds see nim-results, not stew's legacy results" \
	bash ci/test/trace-format-nim-extra-paths-test.sh

# ct-build's build-once is bounded; a stall leaves its evidence and is
# retried once without the repro daemon.
lint_step "a stalled build-once is bounded, dumped and retried without the daemon" \
	bash ci/test/bounded-build-once-test.sh

# build-once takes CLI_SPEC_SRC from the checkout it builds, so a worktree
# never compiles io-mon's CLI against another checkout's clispec.
lint_step "build-once takes CLI_SPEC_SRC from the checkout it builds" \
	bash ci/test/build-once-cli-spec-src-test.sh

# repro's build actions have no network: build-once fetches every crate of the
# recipe's cargo builds before it starts repro.
lint_step "build-once fetches the recipe's crates before the build" \
	bash ci/test/build-once-crates-test.sh

# The IsoNim Editor instance is built from the sibling checkout; one older than
# repro.lock's revision is named instead of failing to compile.
lint_step "the IsoNim Editor instance says when the IsoNim checkout is too old" \
	bash ci/test/isonim-editor-sibling-check-test.sh

# The dev shell and .envrc export io-mon's source and the three libraries it
# builds on as one set or not at all, so reprobuild never compiles io-mon
# against libraries from another revision set. Measured 0.13 s at
# codetracer 063857c57 plus this change.
lint_step "the dev shell and .envrc export io-mon's sources as one set" \
	bash ci/test/dev-shell-io-mon-src-set-test.sh

# The jobs' background helpers (memory sampler, token refresher) end with the
# job that started them, on a persistent runner too.
lint_step "the CI's background helpers end with their job" \
	bash ci/test/job-lifetime-test.sh

# A GPUI shard gives a bare host the Vulkan driver, cursor theme and D-Bus
# session configuration the window and its compositor need.
lint_step "a GPUI shard provisions what a bare host lacks" \
	bash ci/test/gpui-host-provisioning-test.sh

# CTF-P1b's GPUI story captures are ~1,400 windows; shard 1 alone ran out of
# its job's bound inside them. The shards take round-robin shares, each
# within its step's bound, and one job judges the union.
lint_step "CTF-P1b's GPUI captures are shared over the shards and judged whole" \
	bash ci/test/ctf-p1b-gpui-capture-shards-test.sh

# A step that runs past an earlier failure and needs ct waits on the ct build,
# or the earlier failure resurfaces as a second, misleading `ct ENOENT`.
# The VCS fixture builds a git repository; run under a caller's GIT_DIR it
# once wrote its identity into codetracer's own .git/config.
lint_step "the VCS fixture touches no repository but its own" \
	bash ci/test/plat47-vcs-fixture-test.sh

lint_step "steps that need ct wait on the ct build" \
	bash ci/test/ct-build-gate-test.sh

# Not covered by the `ci/**/*.sh` glob above, and it runs in the deploy lane on
# every push to `cloud`, where a shell defect would surface as a deploy failure
# rather than as a lint one.
lint_step "shellcheck: sibling commit-pin resolver" \
	shellcheck scripts/sibling-pins.sh

# The toolchain half of the same question, and not covered by the glob for the
# same reason. `sibling-pins.sh` pins three REPOSITORIES and says on its own
# passing line that it does not cover the compilers that read them; this is the
# guard that does.
lint_step "shellcheck: toolchain resolver" \
	shellcheck scripts/toolchain-pins.sh

# Its contract suite runs here for the same reason the others do -- pure bash
# and git, no nix, no network, under a second -- and because the thing it
# actually asserts is that the guard's FAILURE PATHS accuse the right thing.
# A guard that reports "flake.lock has no locked rev for input 'runquota'"
# when python3 is merely absent sends the reader to edit a correct pin, and
# that defect is invisible to shellcheck and to every happy-path run.
lint_step "contract suite: flake pin alignment guard" \
	bash ci/test/flake-pin-alignment-test.sh

# Same reasoning for its sibling guard: pure bash, git and python3 over
# throwaway repos, and what it asserts is that a BEHIND pin is named with its
# remedy while a missing python3, an unparseable lock or a missing checkout is
# never reported as one.
lint_step "contract suite: reprobuild dependency pins guard" \
	bash ci/test/reprobuild-dependency-pins-test.sh

# The real tree's two locks: every sibling both pin, pinned at one revision.
# `repro.lock` once lagged `flake.lock` by an `isonim-tui` the code needed
# (2026-10-26); this is the gate that would have said so before a push.
lint_step "sibling pins: repro.lock agrees with flake.lock" \
	bash ci/test/repro-lock-flake-lock-agreement.sh

# The catalog coverage guard has the same exposure, and more ways to earn it:
# it PARSES four inputs (repro.nim, two reprobuild source files, repro.lock),
# and a parser that rots reports the whole recipe unresolved and sends the
# reader to move a catalog pin that is correct. The suite drives the real
# script over fixture trees through its overrides -- no nix, about two seconds
# -- and reconstructs the defect it was written for: a catalog without
# `shellcheck` (reprobuild-packages 9d9176bff5c5) under a reprobuild that lists
# `shellcheck` as moved, and a moved name placed in `buildDeps:`,
# `nativeBuildDeps:` or `runtimeDeps:`, which reprobuild resolves (and fails)
# exactly as it does `uses:`. Every extraction-failure case asserts the pin
# remedy is ABSENT. Measured 2026-10-26 at codetracer 845e390fb2 plus this
# change: mutations of the guard (dropping the moved-name exclusion, the
# lock-equality check, the three extra dependency blocks, the block-name
# normalisation) each fail 3-12 of its 151 assertions.
lint_step "contract suite: reprobuild catalog coverage guard" \
	bash ci/test/reprobuild-catalog-coverage-test.sh

# ...and the guard itself, against the REAL pins. The suite above proves the
# script; only this proves the pair is in step. It locates the two pinned trees
# with `nix eval` on this flake's own inputs -- nix is on PATH here, because
# this stage is entered with `nix develop`, as the backend-manager suite below
# also relies on -- and reads only text after that, so it costs two small
# input fetches on a cold store and under a second on a warm one. STRICT, so a
# runner where it could not run fails by name instead of skipping: the lane
# exists to make the drift impossible to miss, and a skip here would be the
# 2026-09-30 gap again. `just test` runs it too, non-strict.
lint_step "reprobuild catalog covers every repro.nim uses: name (real pins)" \
	env CT_CATALOG_COVERAGE_STRICT=1 bash scripts/test-reprobuild-catalog-coverage.sh

# The Windows tree-sitter contribution repro.nim imports must target the
# interface the pinned reprobuild's stdlib declares. Only Windows extracts it,
# so a stale import failed every Windows dev env and no Linux job saw it. Reads
# the same two pinned trees as the step above; STRICT for the same reason.
lint_step "repro.nim's tree-sitter contribution targets the pinned stdlib interface" \
	env CT_TS_CONTRIBUTION_STRICT=1 bash ci/test/repro-tree-sitter-contribution-matches-stdlib.sh

# The same argument for the lock-node-dates guard, and it needed making twice
# over: that guard has SEVEN failure paths that could accuse the wrong thing,
# including reading a commit date out of a fork that merely shares a directory
# name with the repository a node pins, and telling the reader to hand-edit
# this lock about a node a sibling flake wrote. The suite drives real git
# checkouts with controlled committer dates in throwaway trees, asserts both
# the right diagnostic and the absence of the wrong one for every case, and
# records the nine mutations it was proven live against.
lint_step "contract suite: flake lock node dates guard" \
	bash ci/test/flake-lock-node-dates-test.sh

# scripts/test-python-version-alignment.sh is the static+artifact guard on the
# ONE place this repo chooses a Python version (nix/python.nix). It sits here
# for the same reason the pin guard does: it is not under ci/, so the glob at
# the top does not reach it.
lint_step "shellcheck: python version alignment guard" \
	shellcheck scripts/test-python-version-alignment.sh

# And its contract suite runs here because this guard is unusually exposed to
# passing vacuously: most of what it compares (a venv, a built `.so`, a sibling
# checkout) may simply be absent, and a guard that finds nothing to compare and
# exits 0 is indistinguishable from a guard that checked everything. The suite
# drives it against synthetic trees with one seeded defect each -- including
# one case that MOVES the pin and asserts the verdicts invert, which is what
# proves no version is written into the guard as a literal. Pure bash, stub
# interpreters, no nix, no real Python, about a second.
lint_step "contract suite: python version alignment guard" \
	bash ci/test/python-version-alignment-test.sh

# ci/unfold-submodules.sh is what makes codetracer-native-backend's `path:`
# flake inputs resolvable in `Cross-Repo Integration Tests`. Its suite is pure
# bash + git against repositories it builds under mktemp -- no siblings, no
# network, seconds -- and the defect it guards (an unfold that is PARTIAL and
# reports success) is invisible until a Nix evaluation four steps later, so it
# belongs in the cheapest lane that will run it.
lint_step "contract suite: submodule unfold for path: flake inputs" \
	bash ci/test/unfold-submodules-test.sh

# direnv is a declared package of this repo's dev shell because
# src/db-backend/build.rs shells out to it. That declaration cannot put direnv
# in a SIBLING's dev shell, and a step that reached for one died with
# `exec: direnv: not found` / exit 127. Static, pure bash, no nix.
lint_step "contract suite: direnv comes from a dev shell we define" \
	bash ci/test/direnv-provenance-test.sh

# .envrc fetched the direnv flake-overrides plugin from a redirect to a moving
# branch; when its bytes changed, direnv logged a hash mismatch and the dev
# shell loaded with NO sibling overrides and exit 0, so `direnv exec` builds
# silently used the flake-locked inputs. The suite runs the committed .envrc
# under the real direnv with a fetch that fails, with a plugin that defines
# nothing, and with a sibling plugin as a positive control. Bash + direnv + git, no nix, no network.
lint_step "contract suite: .envrc stops without the flake-overrides plugin" \
	bash ci/test/envrc-flake-overrides-plugin-test.sh

# push-gpg-public-key and push-install-script have failed in every completed
# `dev` run for weeks with "experimental Nix feature 'nix-command' is disabled",
# because they run `nix develop` without ever installing Nix. Static, pure bash.
lint_step "contract suite: a job that runs nix installs Nix first" \
	bash ci/test/nix-provisioning-test.sh

# push-install-script publishes install-on-distributions.sh as the public
# install script, and waits for this job. The suite runs the installer for
# real, in dry-run, against a local folder of release files served by a stub
# curl: nothing is downloaded or installed. Bash + coreutils, no gpg.
lint_step "contract suite: the public installer checks what it downloads" \
	bash ci/test/install-on-distributions-test.sh

# Naming a private substituter and supplying a credential for it are two edits
# in two files, and doing only the first costs a 401 from `nix-cache-info`, a
# disabled cache, and a full source build of everything not on cache.nixos.org.
# That is what six launcher- and recorder-triggered runs died of, as crates.io
# 403s inside a vendor derivation nobody expected to be built at all. Static,
# python3 + PyYAML over `.github/` as committed.
lint_step "contract suite: a private substituter comes with a credential" \
	bash ci/test/private-substituter-credential-test.sh

# Release jobs use the shared scoped credential implementation rather than
# persisting an installation token in global Git URL rewrites. Offline wiring
# checks and mutation controls; the shared action owns the functional suite.
lint_step "contract suite: release Git credentials stay scoped to the job and organization" \
	python3 ci/test/release-git-auth-test.py

# The guard for this whole shape: no ci/lint script may let one failing step
# hide another. It drives every ci/lint/*.sh with a PATH in which every
# external command fails, and asserts each still reports every step it declares.
lint_step "contract suite: lint-step isolation (no step can hide another)" \
	bash ci/test/lint-step-isolation-test.sh

# scripts/require-runtime-assets.sh is the end-of-build guard that a produced
# `ct` can actually start. It is exactly the shape of thing that can rot into a
# vacuous pass -- read no contract, check nothing, print "ok" -- so its own
# contract suite runs here. Pure bash, synthetic trees, about a second.
lint_step "contract suite: runtime-asset guard (a built ct can start)" \
	bash ci/test/require-runtime-assets-test.sh

# The backend-manager derivation's checkPhase excludes one unit test and one
# whole test target from the nix build sandbox, because that sandbox cannot
# supply what they need. Exclusions like that fail by growing until "green"
# means "the tests stopped running", so the phase carries guards against that --
# and this suite is what proves the guards work, by reintroducing each defect
# and asserting the matching guard catches it.
#
# It runs here because it is cheap and self-contained: it reads the checkPhase
# with `nix eval` and drives it against a stub `cargo`, so it needs no rustc and
# no 86-crate compile. The alternative -- learning that a guard was broken from
# `nix build .#codetracer` -- costs that whole compile and blocks six jobs.
# Without nix on PATH it skips loudly rather than passing quietly.
lint_step "contract suite: backend-manager checkPhase exclusion guards" \
	bash ci/test/backend-manager-check-phase-test.sh

# nix/overlays/crates-io-download-url.nix is what lets `importCargoLock` fetch a
# crate at all: crates.io's API host answers 403 to every `curl/*` User-Agent,
# which is exactly what `pkgs.fetchurl` sends, so without it `nix build
# .#backend-manager` / `.#codetracer` dies on its first dependency and takes six
# jobs with it. It runs here for the same reasons the suite above does -- it
# instantiates rather than builds, so it needs no rustc and downloads no crate --
# and because the alternative is learning that the fix rotted from a full nix
# build. Its one live request is deliberate: only a real request can notice the
# CDN adopting the API host's policy.
lint_step "contract suite: crates.io download URL (crate sources are fetchable)" \
	bash ci/test/crates-io-download-url-test.sh

# flake.lock is machine-written and hand-edited anyway, and nix checks every
# field of a locked input -- not just `rev` and `narHash`. Commit 4d15c1ea moved
# `codetracer-trace-format-nim`'s revision and hash and left `lastModified` at
# the OLD revision's commit date; `nix develop` then refused the input outright
# ("mismatch in field 'lastModified'"), killing all four arms of the LRC desktop
# edge (run 34815351506) before anything had evaluated. Nothing local could
# notice, because a workspace `.envrc` overrides that input with a sibling path
# and never fetches the github node at all. It runs here because it needs no nix
# and no toolchain -- one GitHub API request per direct input, about thirty --
# and because the alternative is finding out from a CI job that never got a
# shell.
# THIS STEP HAS NEVER ONCE COMPARED ANYTHING, AND THAT IS A WIRING DEFECT IN
# THIS JOB, NOT IN THE SUITE. `lint-bash` mints an installation token
# (`steps.ci_token.outputs.token`) and hands it to setup-nix and to
# actions/checkout, but the `- run:` step that invokes THIS file carries no
# `env:`. So inside the lint shell `gh auth status` fails and neither
# GITHUB_TOKEN nor GH_TOKEN is set, the suite's own `bail_or_skip` fires, and
# because it is correctly a HARD failure in CI it exits 1 having made zero
# requests. Verified on dev@dd971ae36, run 34934002629 / job 104187522246:
#
#     ERROR: ci/test/flake-lock-metadata-test.sh cannot run.
#     Reason: no authenticated GitHub access (need 'gh auth status' to pass, ...)
#     --> FAILED (contract suite: flake.lock records the commit dates it claims, exit 1, 0s)
#
# Zero seconds. A guard that exists and has never run is WORSE than no guard,
# because the registration below reads as coverage. The remedy is an `env:` with
# GH_TOKEN on that step in .github/workflows/codetracer.yml -- deliberately not
# done here, because it puts a credential in the environment of every script
# this file runs and several of them branch on exactly that, so it wants its own
# change and its own verification.
#
# Until then the network half of this invariant is unenforced, and the only
# thing actually checking it in CI is scripts/test-flake-lock-node-dates.sh,
# which needs no credential and runs in `just test` (test-non-gui), where it
# compared 14 real nodes on its first run. That guard covers the nodes with a
# sibling checkout and says on every pass which ones it did NOT reach -- 211
# locally, and the three metacraft-labs repositories among them
# (`ethereum-nix` twice, `nim-results-src`) are visible to THIS step alone.
lint_step "contract suite: flake.lock records the commit dates it claims" \
	bash ci/test/flake-lock-metadata-test.sh

# The Nix lane consumes siblings as flake inputs; every other lane clones them.
# Nothing made the two agree on a branch until `codetracer-trace-format` was
# found declared `/main` in flake.nix while the workflow cloned it at `dev`, 55
# commits apart — which broke `nix build .#codetracer` alone, with 13 compile
# errors in db-backend, while the lanes that clone stayed green. Two files, two
# greps, no nix.
lint_step "contract suite: sibling flake inputs track the branch CI clones" \
	bash ci/test/sibling-input-branch-test.sh

# The suite above holds the two lanes to the same BRANCH. That is agreement,
# not determinism: a branch tip moves, so the same codetracer commit built on
# two days took two different sibling revisions and nothing could say which
# artifact a commit was supposed to produce. `flake.lock` already records the
# exact revision each of the three build siblings resolves to, so the fix was
# to feed those revisions to the clone lane and then ASSERT the cloned trees
# are at them. This suite covers that guard, and it is registered here rather
# than left to be discovered because an unrun check is the defect it exists to
# catch. Pure bash + git + python3 over mktemp fixtures; no nix, no network.
lint_step "contract suite: build siblings are pinned to commits, not branches" \
	bash ci/test/sibling-pins-test.sh

# A sibling reprobuild compiles against must prove it is at or ahead of the
# pinned reprobuild's own pin for it; a persistent runner's shallow checkouts
# could not (zgui.yml run 46139386810). Pure bash + git over mktemp fixtures.
lint_step "contract suite: siblings reach the pinned reprobuild's pins" \
	bash ci/test/reprobuild-pinned-siblings-reachable-test.sh

# The suite above covers three REPOSITORIES; this one covers the COMPILERS that
# read them, which the suite above explicitly does not and says so. Registered
# here rather than left to be discovered for the same reason: an unrun check is
# the defect it exists to catch. Its own arms are mostly failure paths, because
# every way a toolchain guard can be wrong looks like it working -- an ambient
# `nim` that resolves into the store, a `--require` naming a tool that is not
# declared, an emptied tool list. Pure bash + git + python3 over mktemp
# fixtures; no nix, no dev shell, no network.
lint_step "contract suite: the toolchain that answered is the one this commit declares" \
	bash ci/test/toolchain-pins-test.sh

# The Electron the desktop artefact bundles, and the dependency set beside it.
# Run WITHOUT an artefact here, which exercises the half that needs no build:
# the pin is exact, the lockfile resolves to it, and no build script installs
# Electron without naming a version. The artefact half runs inside
# `appimage-scripts/build_appimage.sh`, on the staged AppDir, because that tree
# is deleted the moment the build script exits.
lint_step "Electron pin + dev-dependency prune (static half)" \
	bash ci/test/electron-supply-chain.sh

# Its own arms are the failure paths -- a range where an exact version belongs,
# a lock that resolves elsewhere, a dev-only package staged into the artefact.
# A guard whose red path has never executed is a guard nobody has tested.
lint_step "contract suite: Electron pin + dev-dependency prune" \
	bash ci/test/electron-supply-chain-test.sh

# The versions of Node.js, Electron and brotli in a finished package. The check
# itself runs on the staged AppDir and on the macOS app; its failure paths run
# here, on small planted files.
lint_step "contract suite: shipped runtime versions" \
	python3 ci/test/shipped-runtimes-test.py

# Whether every path inside a shipped desktop bundle resolves inside it. Run
# WITHOUT a bundle here, which exercises the half that needs no build: the
# stager exists and is tracked, and repro.nim's two staging steps copy
# node_modules' CONTENTS rather than the symlink. The artefact half runs in the
# `dmg-build` workflow job, on `non-nix-build/CodeTracer.app`, because that is
# the only place and moment the tree exists.
lint_step "desktop bundle self-containment (static half)" \
	bash ci/test/desktop-bundle-self-contained.sh

# Its arms are the failure paths, and the first one is the reason the defect
# shipped: an ABSOLUTE /nix/store symlink whose target EXISTS on the machine
# running the check. A guard written as "find broken symlinks" is green on the
# exact artefact that is broken for every user.
lint_step "contract suite: desktop bundle self-containment" \
	bash ci/test/desktop-bundle-self-contained-test.sh

# The prefix every desktop capture lane assembles takes the `ct` of the dev
# shell's build output (`CODETRACER_BUILD_DIR`), and a missing one fails with a
# message. It used to read `src/build-debug` alone and, under `set -e`, die
# silently in `readlink -f` on any host that builds elsewhere. Pure bash +
# python3 over mktemp checkouts carrying the real script, with a stub `nim`;
# no nix, no build.
lint_step "contract suite: the capture prefix finds the dev shell's ct" \
	bash ci/test/plat45-desktop-prefix-test.sh

# Persistent-runner mounts and permissions are host lifecycle state. This
# source-shape gate refuses any product-workflow copy of the pre-checkout
# cleanup and mutation-tests the predicate that enforces the boundary.
lint_step "contract suite: runner filesystem lifecycle remains host-owned" \
	bash ci/test/runner-lifecycle-ownership-test.sh

# The dev shell's git-hooks guard. Registered here rather than left to be
# discovered: the thing it protects is developer state on a shared checkout, so
# it is never exercised by any other job, and an unrun guard is exactly the
# defect it exists to catch. The suite builds real `git worktree` fixtures under
# mktemp -- the bug is entirely about what `git rev-parse` reports in a linked
# worktree, so a mock would encode the belief under test. Pure bash + git; no
# nix, no network, no siblings.
lint_step "contract suite: a worktree does not reinstall the shared git hooks" \
	bash ci/test/git-hooks-worktree-test.sh

# Its companion: core.hooksPath must never be left relative. git-hooks.nix's
# installer writes `.git/hooks`, which a linked worktree cannot resolve, so git
# runs no hook there at all. Real `git worktree` fixtures and real commits under
# mktemp; pure bash + git; no nix, no network.
lint_step "contract suite: core.hooksPath is never left relative" \
	bash ci/test/git-hooks-path-test.sh

# And: installing the pre-commit hooks must leave Reprobuild's dispatchers in
# their slots, chaining pre-commit, rather than displacing them. Real commits
# in mktemp repositories; pure bash + git.
lint_step "contract suite: the dev shell keeps Reprobuild's hook dispatchers" \
	bash ci/test/reclaim-hook-dispatchers-test.sh

# Its end-to-end companion, with the REAL python pre-commit and prek: a
# dispatcher prek displaced to `.legacy` is overwritten by pre-commit's own
# install unless the dev shell snapshots it first. A negative control proves the
# real tools still clobber it. Refuses (exit 3), never skips, without the tools;
# devShells.lint carries both.
lint_step "contract suite: a dispatcher another hook manager displaced survives the installer" \
	bash ci/test/hook-dispatcher-snapshot-test.sh

# The non-Nix leg of the same hooks (ci/dev/portable-pre-commit.py): what native
# Windows runs at commit time instead of the /nix/store pre-commit shim it cannot
# execute. Registered here because nothing else runs it -- the hosts it serves
# are not CI hosts -- and its failure mode is a check that silently stops
# happening, which only a test notices. Every enabled hook in nix/pre-commit.nix
# must be rendered, guarded and able to refuse a commit; a missing tool or a
# missing pre-commit framework must refuse it too. Real `git commit`s in a
# mktemp repository; python3 + git + bash; no nix, no network. When this lane
# has no pre-commit framework the suite still proves the refusal half, and says
# which half ran.
lint_step "contract suite: the portable (non-Nix) pre-commit layer runs every declared hook" \
	bash ci/test/portable-pre-commit-test.sh

# The macOS reprobuild drivers' daemon-cwd guards. Registered here because the
# hazard is RUNNER-WIDE and cross-job: a driver that leaves a repro daemon
# running poisons whatever runs next on that runner, so the job that fails is
# never the job at fault, and no single lane can observe it. The checker is a
# static reader (no nix, no Darwin, no daemon), and its suite proves it fails by
# running it against the real pre-fix script read out of `origin/dev` rather
# than against a mock of it.
lint_step "contract suite: macOS reprobuild drivers stop the repro daemon" \
	bash ci/test/reprobuild-daemon-guard-test.sh

# The compiled-recorder probes in scripts/detect-siblings.sh. Registered here
# because the thing they get wrong is invisible by construction: a probe that
# tests a CHECKED-IN file instead of a BUILT one reports success on every clone,
# so no job can fail on it and no developer sees a warning -- the breakage lands
# later, inside a recorder's loader, naming a file nobody has heard of. The
# suite builds fixtures under mktemp and needs no ruby, python, nix or network.
lint_step "contract suite: recorder probes track the built artefact" \
	bash ci/test/detect-siblings-recorder-artifacts-test.sh

# The wrapper scripts of the packages, taken out of the scripts that write them
# and run in a folder that holds programs named like the tools they need. Needs
# sh, no package.
lint_step "contract suite: the packages' wrappers start nothing of the folder they run in" \
	bash ci/test/packaged-wrappers-planted-test.sh

# `scenario-lane-provision.sh rr` appends only tool directories to
# $GITHUB_PATH, not the backend dev shell's hook output (a stand-in `nix`).
lint_step "contract suite: the rr provisioning writes only tool directories to PATH" \
	bash ci/test/scenario-lane-provision-rr-test.sh

# The check that a Windows portable recording's START boundary is accepted by
# the ct-mcr this commit builds, held to its verdicts with a stand-in ct-mcr
# (ci/test/portable-start-boundary-check.sh). No recorder, no recording.
lint_step "contract suite: a refused portable START boundary fails by name" \
	bash ci/test/portable-start-boundary-check-test.sh

# The same detector decides which `nargo` the dev shell runs. A noir sibling's
# build, from whatever that checkout was on when last built, must not shadow
# the flake's pinned nargo unless asked for by name: when it did, one machine's
# stale build made the Noir db-backend tests record containers the reader
# refuses. Pure bash fixtures, no noir needed.
lint_step "contract suite: the dev shell's nargo is not shadowed by a sibling build" \
	bash ci/test/detect-siblings-nargo-test.sh

# Likewise for `nim`: a codetracer-nim sibling's bin/nim is whatever that
# checkout last built, and with it first on PATH a stale build compiled the
# db-backend tests' Nim fixtures instead of the pinned fork. Pure bash fixtures.
lint_step "contract suite: the dev shell's nim is not shadowed by a sibling build" \
	bash ci/test/detect-siblings-nim-test.sh

# A lane that runs with graceful skipping off excludes, by name, the tests it
# does not provide the tools for. A misspelled or stale entry excludes nothing
# and says nothing, so every entry must name a test binary that exists, and
# the job that does run it: no test may be excluded everywhere (`NO LANE`).
lint_step "contract suite: lane not-provided lists name real tests and the lane that runs each" \
	bash ci/test/lane-not-provided-test.sh

# A Nim test lane gives every file its own CODETRACER_HOME and XDG roots and
# fails, naming the file, when one touched the user's own CodeTracer state
# (its cache included); every other entry point that exports a scratch
# CODETRACER_HOME fails the same way from its EXIT trap. The suite runs the
# real runner over fixture files that leak the way a child ignoring the
# overrides would, in a scratch HOME. Pure bash, a `nim` stub.
lint_step "contract suite: a test lane's user-state guard names the file that touched real state" \
	bash ci/test/lane-user-state-guard-test.sh

# A Nim test lane ends when its files do: the runner waits for its file
# subshells only, not for the user-state sandbox's RunQuota relay, which
# exits only with the runner's shell. A bare `wait` there hung every lane
# once a host had an endpoint to relay. The suite runs the real runner with a
# relay-shaped job in its shell and a `nim` stub; python3 for the stand-in.
lint_step "contract suite: a test lane does not wait for its own RunQuota relay" \
	bash ci/test/lane-runner-relay-wait-test.sh

# No committed lock file names a path on the machine that wrote it (a
# /home/ checkout or a /tmp/ worktree instead of a sibling's remote): one
# landed on agents and was fixed in 44f2a89ac1e. Pure grep, with a planted
# control.
lint_step "contract suite: no lock file names a local path" \
	bash ci/test/lock-local-paths-test.sh

# A lane may run its files several at a time (ci/lib/job-pool.sh). The suite
# runs the real runner over fixture files, a slow one first and a failing one
# among them, and holds the pool to the serial run's report: lane order, the
# same totals, a failing file's whole output, a time per file. Pure bash, a
# `nim` stub.
lint_step "contract suite: a test lane's file pool reports as the serial run does" \
	bash ci/test/lane-pool-test.sh

# The VS Code sources ci/test/cua-keymap-extractor.sh caches go under
# $CODETRACER_HOME/cache when that is set, and exactly where they always went
# when it is not; on 2026-11-02 the lint-nim stage left them in a developer's
# real ~/.cache/codetracer. Runs the real script with a failing `curl` stub,
# in a scratch HOME. Pure bash.
lint_step "contract suite: the CUA keymap extractor caches under CODETRACER_HOME" \
	bash ci/test/cua-keymap-extractor-cache-test.sh

# ci/test/editor-model-case-floor.sh reads each milestone's FLOOR line from
# CodeTracer-Platform.milestones.org or from the CodeTracer-Platform.archive-*.org
# files its completed milestones move into, and fails on a milestone found in
# none of them or in two. Runs the real script over fixture trees with
# EDITOR_FLOOR_READ_ONLY=1, which stops before any suite is built. Pure bash.
lint_step "contract suite: the editor case floors are read from the milestone file or its archives" \
	bash ci/test/editor-model-case-floor-test.sh

# The same lists name two crates' tests, and nextest refuses a filterset that
# names a binary its crate does not have; the lane that runs an entry selects
# it from the same line. not-provided-filter.sh is the one place a list becomes
# a filterset, both ways. Pure bash fixtures, no cargo.
lint_step "contract suite: not-provided-filter.sh restricts a list to one crate and selects a lane's entries" \
	bash ci/test/not-provided-filter-test.sh

# The other half of the same defect: an honest detector reporting "not built" is
# still a red job if no job builds it. Registered here because the check reads
# the workflow statically -- it needs neither a runner nor a recorder -- and
# because the gap it closes was invisible to every lane by construction: the
# jobs that needed the artefact were the jobs that did not build it.
lint_step "contract suite: a job that clones a recorder builds it" \
	bash ci/test/recorder-clone-implies-build-test.sh

# The self-hosted runner defect register (ci/runner/README.md). A document is
# not usually a lint target, but this one makes checkable claims -- "gate X
# runs", "commit Y fixed it", "there are seven of these" -- and it was written
# because the list previously lived in one person's head and got recounted as
# five. Unchecked prose decays faster than code: the assertion gets corrected
# and the sentence describing it does not. Only existence and counts are
# asserted, never line numbers, which drift honestly.
lint_step "contract suite: the runner defect register still cites real things" \
	bash ci/test/runner-register-citations-test.sh

# THE RUST TEST-ASSERTION GATE. `tools/check-test-assertions.sh` is a vendored
# copy of a lint codetracer-pm (then named codetracer-specs) has shipped "for
# the product repos" since M0. This repository invoked it NOWHERE, and could
# not have: the specs repo is
# never checked out here. A guard was written, shipped, and connected to
# nothing -- which is how assertion-less Rust tests came to live inside a
# required gate. The glob at the top does not reach `tools/`.
lint_step "shellcheck: Rust test-assertion lint (vendored from codetracer-pm)" \
	shellcheck tools/check-test-assertions.sh

# The baseline itself runs in lint-nim, whose CI job provisions codetracer-pm
# for the mandatory drift comparison. Its filesystem contracts need no sibling.
lint_step "Spec-reading scripts use codetracer-pm and require their inputs" \
	python3 ci/test/spec-checkout-paths-test.py

# THE RUST TEST-CRATE COVERAGE GATE. The assertion baseline in lint-nim asks
# whether a Rust test ASSERTS anything; this one asks whether the test
# RUNS at all. `ci/test/test-lane-coverage.sh` answers that for Nim and
# `ci/test/shell-gate-coverage.sh` for shell gates, and neither can answer it for
# Rust: lanes enumerate FILES, and Rust tests are selected wholesale by
# `cargo test` with the CRATE as the unit, so a crate nothing runs cargo test in
# is dark in a way no per-file rule can express. Five were, holding 61 tests.
#
# Same lane and the same reason as the assertion baseline: pure bash + awk +
# git over the committed tree, no nix, no network, no cargo, seconds. It holds
# the dark set to an ENUMERATED baseline and fails in both directions -- a newly
# dark crate is a line the baseline lacks, and a crate that gets wired up is a
# line the actual set lacks, so an entry cannot outlive the defect it records.
# Its recognition rules are checked against ci/test/rust-test-crate-coverage.
# fixture.txt before it is allowed to scan, so it cannot rot into a no-op.
lint_step "shellcheck: Rust test-crate coverage gate" \
	shellcheck ci/test/rust-test-crate-coverage.sh
lint_step "contract suite: every Rust crate with tests is run (enumerated baseline)" \
	bash ci/test/rust-test-crate-coverage.sh

# Exercise the shell argument boundary without launching Electron.
lint_step "contract suite: Playwright recipe arguments stay intact" \
	bash ci/test/e2e-argument-forwarding-test.sh

# The agent instructions must name the directory those Playwright recipes run,
# and no spec may sit where no Playwright config collects it. Pure bash + git.
lint_step "contract suite: AGENTS.md names the Playwright suite the recipes run" \
	bash ci/test/agents-md-playwright-dir-test.sh

# The About dialog's license notices (codetracer-pm GUI/About-Dialog.md §4):
# every component CodeTracer ships — each lock file's packages, each declared
# Nim library, vendored file and font — has a disclosure entry in
# resources/third-party-notices.json, or the check names it; and the check's
# own red/green shows it does. Pure python3 + git over the committed tree.
lint_step "the third-party notices cover every shipped component" \
	python3 scripts/third-party-notices.py check
lint_step "contract suite: the third-party notices check fails by name" \
	bash ci/test/third-party-notices-check-test.sh

lint_summary
