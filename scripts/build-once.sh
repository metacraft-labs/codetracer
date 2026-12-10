#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# Reprobuild is the only build system. The value is the reprobuild host id the
# rest of this script (and scripts/build.sh, through the published build
# environment) branches on.
case "$(uname -s)" in
Darwin) ct_reprobuild_host="darwin" ;;
Linux) ct_reprobuild_host="linux" ;;
MINGW* | MSYS* | CYGWIN*) ct_reprobuild_host="windows" ;;
*)
	echo "build-once: unsupported host $(uname -s): CodeTracer builds with Reprobuild on Linux, macOS and Windows only." >&2
	exit 1
	;;
esac

# A failed build must not leave yesterday's runnable renderer behind.
#
# The webpack bundle (`frontend_bundle.js`) is gitignored, so a build that dies
# before webpack runs (a compile that hits a disk quota, say) leaves whatever
# the last successful build wrote, and nothing in `git status` says so: the
# next `ct` starts against a bundle of unknown age. So a
# non-zero exit of a `build` removes the bundle from both places it is kept,
# the webpack output and the published copy; the next build restores it. The
# status the failure ended with is kept even when the removal itself fails.
# `watch` and the other reprobuild subcommands are left alone: a watcher that
# is interrupted has not failed to build anything.
ct_invalidate_renderer() {
	local out_root="src/build-${CODETRACER_CONFIG:-debug}-repro"
	rm -f -- "$CT_ROOT/src/public/dist/frontend_bundle.js" \
		"$CT_ROOT/src/public/dist/frontend_bundle.js.map" \
		"$CT_ROOT/$out_root/public/dist/frontend_bundle.js" \
		"$CT_ROOT/$out_root/public/dist/frontend_bundle.js.map"
}
ct_renderer_exit() {
	local status="$?"
	if [ "$status" -ne 0 ] && [ "${CODETRACER_REPROBUILD_COMMAND:-build}" = build ]; then
		if ct_invalidate_renderer; then
			echo "build-once: build failed; renderer bundle invalidated" >&2
		else
			echo "build-once: ERROR: failed to invalidate renderer after build failure" >&2
		fi
	fi
	exit "$status"
}
trap ct_renderer_exit EXIT

# Bootstrap the dev-shell PATH when key build tools (nim, node) are not
# already available.  The .direnv/flake-profile-*.rc file is the nix-direnv
# cached evaluation of the codetracer flake — sourcing it is instant (no
# network, no nix evaluation) and sets PATH, NIX_*, etc. as the dev shell did
# WHEN THE CACHE WAS WRITTEN.  This makes `just build-once` work from a plain
# terminal that hasn't run `direnv allow` or `nix develop`.
#
# IT IS A CACHE, NOT AN EQUIVALENT OF `nix develop`, AND THE DIFFERENCE IS NOT
# COSMETIC.  nix-direnv does not revalidate this file on a flake input bump, so
# it can name store paths arbitrarily older than the ones a live `nix develop`
# would give you.  Sourcing it therefore makes a toolchain OLDER, silently, and
# the thing it makes older is not always a compiler.
#
# Measured here, 2026-10-12, aarch64-darwin.  The rc in this checkout was
# written 2026-08-27 and names
#   CODETRACER_PYTHON_CMD=/nix/store/xx6ypzy…-python3-3.12.13-env  (registered
#   2026-08-18), while a live `nix develop` resolves it to
#   /nix/store/jnf5kir…-python3-3.12.13-env  (registered 2026-10-12).
# The Python recorder is selected by that interpreter, and the 08-18 one writes
# CTFS container v4, which the current replay-server refuses:
#   "CTFS container version 4 is not readable: this reader reads versions 5 and 6"
# A reviewer's advice to "re-enter the dev shell via the cached profile" to
# refresh a stale recorder was followed and would have made it two months
# staler.  All three store paths are the same Python 3.12.13, so no version
# check can see this; only the store path can.
#
# So: for a BUILD this cache is fine and is why it exists.  To refresh anything
# that is pinned by a store path — the Python recorder above being the case
# that has already cost two days — run a real `nix develop`.  The dev shell's
# own `_ct_venv_matches_pin` (nix/shells/main.nix) now compares interpreter
# PATHS for exactly this reason.
#
# The profile carries the dev shell's whole shellHook, which prepares the git
# checkout enclosing the CURRENT directory (`node_modules` link, hook config,
# git hooks). It is therefore sourced from inside this repository: invoked
# from another one (`bash /path/to/codetracer/scripts/build-once.sh`), the hook
# would otherwise prepare that repository instead.
# scripts/test-build-once-profile-cwd.sh
if ! command -v node >/dev/null 2>&1 || ! command -v nim >/dev/null 2>&1; then
	for _direnv_rc in "$CT_ROOT/.direnv"/flake-profile-*.rc; do
		if [ -f "$_direnv_rc" ]; then
			_ct_caller_dir="$PWD"
			cd "$CT_ROOT"
			# shellcheck source=/dev/null
			source "$_direnv_rc"
			cd "$_ct_caller_dir"
			unset _ct_caller_dir
			break
		fi
	done
fi

# Generate isonim's build/tailwind-styles.json before any frontend Nim
# compile. ``src/frontend/ui_js.nim`` transitively imports
# ``isonim/dsl/tailwind``, which ``staticRead``s that file at Nim compile
# time — a missing file is an uncatchable compile error
# (see isonim/src/isonim/dsl/tailwind.nim), so the ``frontend-ui-js``
# build action fails without it. ``build-tailwind.sh`` regenerates it each
# run (cheap), driving the extract over BOTH isonim's and CodeTracer's own
# ``.nim`` sources so frontend-only utility classes are not silently
# dropped. Failures must propagate — the uncatchable staticRead otherwise
# resurfaces as an opaque Nim compile error several minutes later.

# The tree-sitter-nim parser, generated from its grammar: `src/parser.c` is
# not tracked, and src/db-backend compiles it through the tree-sitter-nim path
# dependency. The dev shell's hook generates it on entry, but a build that
# never entered that shell -- `repro exec`, a fresh worktree, CI steps that
# run a captured environment -- reached cargo without it and failed on
# "parser.c: No such file or directory". The build generates it itself, with
# the dev shell's `tree-sitter`, the way non-nix-build/build_db_backend.sh
# does; when the file is current this only checks its age. It needs no
# sibling, so it runs before the sibling check, which reports the file as
# missing otherwise. (A stripped-down tree with neither the generator nor the
# grammar -- the build-once contract tests' fixtures -- has nothing to do.)
if [ -f "$CT_ROOT/non-nix-build/ensure_tree_sitter_nim_parser.sh" ]; then
	ROOT_DIR="$CT_ROOT" "${BASH:-bash}" "$CT_ROOT/non-nix-build/ensure_tree_sitter_nim_parser.sh"
fi

# Sibling repos first -- before ANY build step, including build-tailwind.sh,
# which itself drives an extract over ../isonim's sources. Every consumer of a
# missing sibling degrades badly (nim silently ignores a nonexistent --path;
# cargo path deps fail with "failed to load manifest"; build.rs used to skip
# its link directives and leave 81 undefined `mcr*` symbols), so the only place
# the workspace can be diagnosed by name is here, up front.
# The private siblings repro.lock cannot pin (flake.lock is their only lock)
# are cloned at flake.lock's revision when missing, as CI's
# setup-db-backend-siblings does, so the check below does not refuse a
# workspace `repro ws enable codetracer` has fully provisioned.
"${BASH:-bash}" "$SCRIPT_DIR/provision-flake-only-siblings.sh"
"${BASH:-bash}" "$SCRIPT_DIR/require-siblings.sh"
# A caller that needs the build-input siblings to be exactly the locked ones
# (the launcher <-> recorder E2E gate) asks for it here, naming at most one
# sibling it deliberately builds off-lock: the recorder under test.
if [ -n "${CODETRACER_OFF_LOCK_SIBLING:-}" ] || [ "${CODETRACER_REQUIRE_LOCKED_SIBLINGS:-}" = 1 ]; then
	"${BASH:-bash}" "$CT_ROOT/ci/sibling-lock-agreement.sh" "$CT_ROOT"
fi

# THE SIBLING, NOT REPRO'S OWN COPY. `config.nims` reads four of these variables
# AFTER the matching workspace sibling, so a set variable overrides the sibling.
# The dev shell's hook sets them (to the flake inputs). A shell that never ran
# that hook leaves them unset: `nix print-dev-env` output sourced into a
# script, `repro exec`, a captured environment. The `repro` command then
# fills them itself. Its Nix wrapper runs `--set-default` with the copies
# reprobuild was built against, and the actions inherit them. Measured
# 2026-11-25, repro 0.2.31: `ct-binary` compiled `print_trace.nim` against
# reprobuild's `/nix/store/gmavsg36…` copy of codetracer-trace-format-nim,
# which lacks `forEachMarkerEvent`, while the sibling at its pin had it
# (reprobuild-pm issue 2026-11-25-a-daemon-hosted-codetracer-build-compiles-
# print-trace-against-a-trace-format-copy-without-formarkerevent). So an
# unset variable is pinned here to the sibling, and a value the caller set is
# left alone.
#
# CLI_SPEC_SRC is not read by this repository's config.nims (which hard-codes
# libs/nim-cli-spec/src directly), but it IS read by reprobuild's
# bootstrapSiblingPackagePathFlags during interface extraction. Without the
# override here, reprobuild falls back to its baked-in nix store clispec, which
# predates config_check.nim; that path then gets reasserted to the front of the
# Nim search path by protectSdkCompilePaths, while the checkout clispec stays
# behind it. The result is two distinct clispec/model compilation units →
# CliModel type mismatch at cli_extension.nim:639.
#
# It is also read by io-mon's config.nims and by scripts/build-io-mon.sh, which
# keep a value the caller set, so it decides which clispec io-mon's CLI is
# compiled against inside the `ct-io-mon` action.
#
# nim-cli-spec is a submodule of THIS checkout (libs/), not a workspace
# sibling, so it is taken from $CT_ROOT, the checkout being built. It used to
# be `<workspace>/codetracer/libs/nim-cli-spec`, a directory NAME: a build in
# a worktree (or any checkout not called `codetracer`) then compiled io-mon's
# CLI against another checkout's submodule, of whatever age that checkout had.
# Measured 2026-12-05: from a worktree whose own submodule held the pinned
# clispec, the workspace's `codetracer` checkout held an older one without the
# generated `printHelp`, and `ct-io-mon` failed with "attempting to call
# undeclared routine: 'printHelp'" at io_mon/cli.nim(125, 21).
# ci/test/build-once-cli-spec-src-test.sh holds this.
_ct_workspace_root="$(cd "$CT_ROOT/.." && pwd)"
for _ct_pair in \
	CODETRACER_TRACE_FORMAT_NIM_SRC:codetracer-trace-format-nim \
	IO_MON_SRC:io-mon \
	SHM_GSET_SRC:nim-shm-gset \
	TEST_CERTIFICATES_TOOLS_SRC:test-certificates-tools; do
	_ct_var="${_ct_pair%%:*}"
	_ct_dir="$_ct_workspace_root/${_ct_pair#*:}/src"
	if [ -z "${!_ct_var:-}" ] && [ -d "$_ct_dir" ]; then
		export "$_ct_var=$_ct_dir"
	fi
done
if [ -z "${CLI_SPEC_SRC:-}" ] && [ -d "$CT_ROOT/libs/nim-cli-spec/src" ]; then
	export CLI_SPEC_SRC="$CT_ROOT/libs/nim-cli-spec/src"
fi

# CODETRACER_TRACE_FORMAT_NIM_TOOL_PATHS is set by the nix dev shell
# (ci-base.nix exports it from inputs'.codetracer-trace-format-nim.packages.repro-tool-paths).
# Outside the dev shell, derive it by building the tool-paths package from the
# sibling checkout. The nix build result is content-addressed, so subsequent
# runs just do a path lookup with no compilation. The nixos-modules registry
# entry bridges the transitive input the codetracer-toolchains flake resolves
# from the registry (direct nix build without this override fails with
# 'cannot find flake:nixos-modules in the flake registries').
if [ -z "${CODETRACER_TRACE_FORMAT_NIM_TOOL_PATHS:-}" ]; then
	_ct_tfn_root="$_ct_workspace_root/codetracer-trace-format-nim"
	if [ -d "$_ct_tfn_root" ] && command -v nix >/dev/null 2>&1; then
		_ct_nixos_mods="$(nix registry list 2>/dev/null |
			awk '/^system flake:nixos-modules /{print $3}' |
			sed 's/path:\([^?]*\).*/\1/')"
		if [ -n "$_ct_nixos_mods" ]; then
			_ct_tool_paths="$(cd "$_ct_tfn_root" && nix build --no-link --print-out-paths \
				--override-input "codetracer-toolchains/nixos-modules" "path:$_ct_nixos_mods" \
				".#repro-tool-paths" 2>/dev/null)"
			if [ -n "$_ct_tool_paths" ] && [ -f "$_ct_tool_paths" ]; then
				export CODETRACER_TRACE_FORMAT_NIM_TOOL_PATHS="$_ct_tool_paths"
			fi
		fi
		unset _ct_nixos_mods _ct_tool_paths
	fi
	unset _ct_tfn_root
fi
unset _ct_pair _ct_var _ct_dir _ct_workspace_root

"$SCRIPT_DIR/build-tailwind.sh"

# ---------------------------------------------------------------------------
# Single source of truth for the resolved build identity.
#
# `scripts/build.sh` (`just build`) drives this script and then starts watchers
# over the SAME output tree. Re-deriving config -> output root there
# is exactly what let `just build` hardcode one configuration's output tree
# while `just build-once` honoured CODETRACER_CONFIG -- half of issue #599. So this script, which owns the
# derivation, publishes what it resolved and build.sh consumes it rather than
# guessing.
#
# Contract: when CODETRACER_BUILD_ENV_FILE names a path, this script writes a
# shell-sourceable file with exactly these keys, and writes it BEFORE the build
# work starts so a later failure still leaves callers a usable answer:
#
#   CT_BUILD_HOST     reprobuild host id ("darwin" | "linux" | "windows").
#                     Callers must not re-implement the uname case.
#   CT_BUILD_CONFIG   "debug" | "release" (from CODETRACER_CONFIG).
#   CT_BUILD_OUT_ROOT the output tree, relative to the repo root -- the
#                     directory holding bin/ct and the assets livereload
#                     watches.
#
# Values are single-quoted so a path containing spaces round-trips.
# ---------------------------------------------------------------------------
ct_publish_build_env() {
	if [ -z "${CODETRACER_BUILD_ENV_FILE:-}" ]; then
		return 0
	fi
	local host="$1" config="$2" out_root="$3"
	local dir
	dir="$(dirname "$CODETRACER_BUILD_ENV_FILE")"
	mkdir -p "$dir"
	cat >"$CODETRACER_BUILD_ENV_FILE" <<EOF
# Generated by scripts/build-once.sh -- do not edit.
CT_BUILD_HOST='$host'
CT_BUILD_CONFIG='$config'
CT_BUILD_OUT_ROOT='$out_root'
EOF
}

# Reprobuild branch: macOS (Darwin) and Linux both use Nix tool
# provisioning (the codetracer dev shell provisions every `uses:` tool
# into /nix/store, picked up via the cakNix adapter); Windows (MINGW* /
# MSYS* via Git Bash) uses Scoop/PATH provisioning since the codetracer
# DIY toolchain bootstrap (`. env.ps1`) has already populated PATH with
# every tool the codetracer `uses:` clause references on its Windows
# branch. On all three, the codetracer recipe lives in `reprobuild.nim`
# and is built end-to-end via the local `repro` binary.

if [ -n "$ct_reprobuild_host" ]; then
	# Build configuration (debug/release), selected by CODETRACER_CONFIG
	# (default: debug). It picks the reprobuild output tree
	# (`src/build-<config>-repro` on all platforms) and threads the
	# `buildType` reprobuild variant to the recipe so the value participates in
	# the graph cache key (see reprobuild-specs/Standard-Configurations.md and
	# `buildDebugRoot()` in reprobuild.nim, the source of truth). `--release`
	# on a `repro` with the standard-config shorthands is equivalent to
	# `REPRO_VARIANTS=buildType=release`; we set the env directly so this works
	# with any `repro` binary.
	ct_config="${CODETRACER_CONFIG:-debug}"
	ct_repro_out_root="src/build-${ct_config}-repro"
	ct_publish_build_env "$ct_reprobuild_host" "$ct_config" "$ct_repro_out_root"
	# A solved lock describes one platform. Keep the shared Linux solve
	# intact and bind the separately committed Apple-arm solve through repro's
	# whole-build --lock API. The watch CLI has no --lock flag; retain its
	# existing invocation when build.sh starts its incremental watcher.
	# `.` schedules every declared target. Two of them cannot pass on a Mac:
	# `dmg` shells out to system tools the hermetic PATH does not carry, and
	# `docs-book-assets` needs recorder and player builds. CI builds this same
	# target (.github/workflows/codetracer.yml); `just build-dmg` names its own.
	#
	# CODETRACER_REPROBUILD_TARGET may name several selectors, separated by any
	# whitespace, newlines included (`.#frontend-styles .#frontend-public-resources`):
	# `repro build` takes any number of them, and one invocation pays repro's
	# per-invocation work once. That work does not depend on the target: it
	# loads this recipe and every sibling recipe it reaches and checks each
	# one's cached interface, about 45 s on a warm tree, where the cache check
	# of a one-action target is a fraction of a second. A selector never
	# contains whitespace. `read -d ''` reads the whole value, not only its
	# first line, and returns 1 at the end of its input, hence `|| true`. A
	# value that is empty or only whitespace names no selector and gets the
	# default, as an unset one does.
	ct_repro_targets=()
	read -r -d '' -a ct_repro_targets <<<"${CODETRACER_REPROBUILD_TARGET:-}" || true
	if [ "${#ct_repro_targets[@]}" -eq 0 ]; then
		ct_repro_targets=(".")
		if [ "${CODETRACER_REPROBUILD_COMMAND:-build}" = build ] &&
			[ "$ct_reprobuild_host" = darwin ]; then
			ct_repro_targets=(".#macos-app")
		elif [ "${CODETRACER_REPROBUILD_COMMAND:-build}" = build ] &&
			[ "$ct_reprobuild_host" = linux ] &&
			[ -z "${CI:-}" ]; then
			# On Linux dev machines (non-CI), use the `codetracer` aggregate which
			# builds the core app without docs-book-assets. That target requires a
			# full Playwright/display environment and belongs to CI only.
			# CI sets $CI and falls through to `.` which includes docs-book-assets.
			ct_repro_targets=("codetracer")
		fi
	fi
	ct_lock_args=()
	if [ "${CODETRACER_REPROBUILD_COMMAND:-build}" = build ] &&
		[ "$ct_reprobuild_host" = darwin ] && [ "$(uname -m)" = arm64 ]; then
		ct_native_lock="$CT_ROOT/locks/arm64-macosx.lock"
		if [ ! -f "$ct_native_lock" ]; then
			echo "Error: committed native lock is missing: $ct_native_lock" >&2
			exit 1
		fi
		# The file existing is not the same as the file being right. Nothing
		# in the workspace maintains the native solve's sibling pins -- every
		# hook and gate is keyed on `repro.lock` -- so they drift silently,
		# and a build off a drifted file compiles revisions nobody chose and
		# exits 0. Measured at `agents` 0cfb1db300: 7 of 55 dependencies
		# disagreed. See scripts/check-platform-lock-pins.sh's header.
		"${BASH:-bash}" "$SCRIPT_DIR/check-platform-lock-pins.sh" \
			"$ct_native_lock" "$CT_ROOT/repro.lock"
		ct_lock_args=(--lock "$ct_native_lock")
	fi
	if [ -z "${REPRO_VARIANTS:-}" ]; then
		export REPRO_VARIANTS="buildType=${ct_config}"
	elif ! grep -q "buildType=" <<<"$REPRO_VARIANTS"; then
		export REPRO_VARIANTS="${REPRO_VARIANTS},buildType=${ct_config}"
	fi

	# codetracer-trace-format-nim's recipe reads its tool paths (zstd, pcre and
	# its Nim source dependencies) from a schema-1 JSON manifest that the
	# `toolPathsFile` variant selects, and it has no ambient fallback. Without
	# the variant its provider's startup body asserts ("owning builds require
	# --variant toolPathsFile=<absolute JSON manifest>"), and repro 0.2.25
	# reports that as "unsupported provider protocol version 1" -- in daemon
	# mode with no other line (reprobuild-pm
	# issues/2026-11-18-repro-e2fe4eb9-rejects-codetracers-provider-with-unsupported-provider-protocol-version-1.md).
	# The recipe's own flake publishes the manifest as `repro-tool-paths`, and
	# the dev shell exports its path as CODETRACER_TRACE_FORMAT_NIM_TOOL_PATHS
	# (nix/shells/ci-base.nix). A `toolPathsFile=` already in REPRO_VARIANTS
	# wins: on Windows there is no Nix dev shell, and trace-format-nim's own
	# binders (ci/acquire-windows-nim-sources.ps1, then
	# ci/bind-declared-windows-zstd.ps1 under `repro exec
	# ./ci/windows-zstd-prerequisite`) write the manifest and select it in
	# REPRO_VARIANTS, as .github/workflows/codetracer.yml's windows-installer-build
	# does before this script runs.
	if ! grep -Eq '(^|,)[[:space:]]*toolPathsFile[[:space:]]*=' <<<"$REPRO_VARIANTS"; then
		ct_tool_paths="${CODETRACER_TRACE_FORMAT_NIM_TOOL_PATHS:-}"
		case "$ct_tool_paths" in
		/* | [A-Za-z]:[\\/]*) ;;
		*) ct_tool_paths="" ;;
		esac
		if [ -z "$ct_tool_paths" ] || [ ! -f "$ct_tool_paths" ]; then
			echo "Error: the reprobuild build needs codetracer-trace-format-nim's tool-path manifest," >&2
			echo "but REPRO_VARIANTS selects none and CODETRACER_TRACE_FORMAT_NIM_TOOL_PATHS names no absolute file ('${CODETRACER_TRACE_FORMAT_NIM_TOOL_PATHS:-}')." >&2
			if [ "$ct_reprobuild_host" = "windows" ]; then
				echo "On Windows, run trace-format-nim's binders from ../codetracer-trace-format-nim first:" >&2
				echo "  ci/acquire-windows-nim-sources.ps1, then ci/bind-declared-windows-zstd.ps1 under repro exec ./ci/windows-zstd-prerequisite" >&2
				echo "(the windows-installer-build job in .github/workflows/codetracer.yml shows the arguments)." >&2
			else
				echo "The dev shell sets it; outside it, pass REPRO_VARIANTS=toolPathsFile=<absolute JSON manifest>," >&2
				echo "e.g. the output of: nix build --no-link --print-out-paths github:metacraft-labs/codetracer-trace-format-nim/agents#repro-tool-paths" >&2
			fi
			exit 1
		fi
		export REPRO_VARIANTS="${REPRO_VARIANTS},toolPathsFile=${ct_tool_paths}"
	fi

	repro_bin="${REPROBUILD_BIN:-}"
	reprobuild_root="${CODETRACER_REPROBUILD_REPO_PATH:-}"

	if [ -z "$reprobuild_root" ]; then
		for candidate in ../reprobuild ../../reprobuild; do
			if [ -d "$candidate/libs/repro_cli_support" ]; then
				reprobuild_root="$(cd "$candidate" && pwd)"
				break
			fi
		done
	fi

	if [ -z "$reprobuild_root" ] && [ -n "${REPROBUILD_SOURCE_ROOT:-}" ] &&
		[[ $REPROBUILD_SOURCE_ROOT != /nix/store/* ]]; then
		reprobuild_root="$REPROBUILD_SOURCE_ROOT"
	fi

	# WHICH `repro` RUNS, AND WHY IT IS FIT TO.
	#
	# reprobuild is a participating repo of the workspace, so the sibling
	# checkout above is nearly always found, and a developer working on
	# reprobuild beside codetracer wants their own build used. But that build
	# is gitignored output nothing refreshes: on 2026-10-31 a `repro 0.2.6`
	# built 13 days earlier ran here instead of the pinned 0.2.19 and refused
	# the committed lock ("unsupported lock schema … v3 (expected … v2)"),
	# inviting a rewrite of a correct shared artefact to suit a stale tool —
	# and nothing said which binary had spoken (codetracer-pm issue
	# 2026-10-31-build-once-prefers-the-sibling-reprobuild-checkouts-build-
	# over-the-pinned-repro-with-no-version-check.md). So the sibling build is
	# used only when both hold:
	#
	#   * it is fresh: reprobuild's own `scripts/bootstrap_guard.sh decide`
	#     says `skip`, i.e. the engine pair exists, is this host's machine
	#     format, and is newer than every source it is built from. That guard
	#     is the definition `just bootstrap` uses; it is called, not copied.
	#   * its checkout carries the pin: the revision this repo's flake.lock
	#     pins for its `reprobuild` input is an ancestor of the sibling's HEAD,
	#     so the build is at least as new as the tool the dev shell supplies
	#     and can read what that tool wrote (the committed locks among it).
	#
	# Otherwise the pinned `repro` on PATH runs and the reason is printed; with
	# none on PATH the build is refused. REPROBUILD_BIN is an explicit choice
	# and is taken as given. Whichever runs is named before the build, and
	# again if the build fails; one that reports a version older than the
	# build requires is refused, and no other is substituted for it (below).
	ct_repro_origin=""
	if [ -n "$repro_bin" ]; then
		ct_repro_origin="REPROBUILD_BIN"
	fi

	# Print why the sibling checkout $1's build cannot serve this
	# repository, or nothing when it can.
	ct_sibling_repro_unfit_reason() {
		local root="$1" guard decision pinned
		guard="$root/scripts/bootstrap_guard.sh"
		if [ ! -f "$guard" ]; then
			echo "its checkout has no scripts/bootstrap_guard.sh to judge the build's freshness"
			return 0
		fi
		decision="$(bash "$guard" decide "$root" 2>&1 || true)"
		case "$decision" in
		skip\ *) ;;
		*)
			echo "the build is not fresh (bootstrap_guard: ${decision:-no decision})"
			return 0
			;;
		esac
		pinned="$(ct_pinned_reprobuild_revision)"
		if [ -z "$pinned" ]; then
			echo "the reprobuild revision pinned by $CT_ROOT/flake.lock could not be read"
			return 0
		fi
		# A commit HEAD descends from is always present locally, so a pin
		# missing from the object store answers "not an ancestor" as it is; a
		# lazy fetch from a partial clone's promisor could not change that.
		if ! GIT_NO_LAZY_FETCH=1 git -C "$root" merge-base --is-ancestor "$pinned" HEAD 2>/dev/null; then
			echo "its checkout's HEAD ($(git -C "$root" rev-parse --short HEAD 2>/dev/null || echo unknown)) does not contain the pinned reprobuild $pinned (fetch it, or bring the checkout up to the pin)"
			return 0
		fi
	}

	# The revision flake.lock locks for the root's `reprobuild` input. The lock
	# node is looked up through the root's input map, never by the name
	# "reprobuild": node names are assigned by nix and need not match. An
	# input declared with `follows` is a list edge, a path of input names
	# from the root (https://nix.dev/manual/nix/latest/command-ref/new-cli/nix3-flake#lock-files),
	# and is resolved to the node it names.
	ct_pinned_reprobuild_revision() {
		local py
		py="$(command -v python3 || command -v python || true)"
		[ -n "$py" ] && [ -f "$CT_ROOT/flake.lock" ] || return 0
		"$py" - "$CT_ROOT/flake.lock" <<'PY' 2>/dev/null || true
import json, sys
lock = json.load(open(sys.argv[1]))
nodes = lock["nodes"]
def resolve(path, depth=0):
    if depth > 32:
        raise SystemExit("follows cycle")
    node = lock["root"]
    for name in path:
        edge = nodes[node]["inputs"][name]
        node = resolve(edge, depth + 1) if isinstance(edge, list) else edge
    return node
print(nodes[resolve(["reprobuild"])]["locked"]["rev"])
PY
	}

	# Only this host's artefact name is a candidate: `repro.exe` on Windows,
	# `repro` elsewhere. That is the file bootstrap_guard.sh judges, and a
	# `build/` tree shared between a Windows and a WSL checkout carries the
	# other platform's binary under the other name, so taking whichever
	# exists could run a build the guard never looked at.
	ct_unfit_sibling=""
	ct_unfit_reason=""
	if [ -z "$repro_bin" ] && [ -n "$reprobuild_root" ]; then
		case "$ct_reprobuild_host" in
		windows) cand="$reprobuild_root/build/bin/repro.exe" ;;
		*) cand="$reprobuild_root/build/bin/repro" ;;
		esac
		if [ -x "$cand" ]; then
			ct_unfit_reason="$(ct_sibling_repro_unfit_reason "$reprobuild_root")"
			if [ -z "$ct_unfit_reason" ]; then
				repro_bin="$cand"
				ct_repro_origin="sibling reprobuild build, fresh and carrying the pinned revision"
			else
				ct_unfit_sibling="$cand"
				echo "build-once: not using $cand: $ct_unfit_reason" >&2
			fi
		fi
	fi

	if [ -z "$repro_bin" ]; then
		repro_bin="$(command -v repro || true)"
		ct_repro_origin="first repro on PATH"
	fi

	if [ -z "$repro_bin" ]; then
		echo "Error: repro is required for codetracer reprobuild builds on $ct_reprobuild_host." >&2
		if [ -n "$ct_unfit_sibling" ]; then
			echo "The sibling build $ct_unfit_sibling was refused: $ct_unfit_reason." >&2
			echo "Rebuild it (cd $reprobuild_root && just build), set REPROBUILD_BIN to choose a binary explicitly, or put the pinned repro on PATH." >&2
		else
			echo "Set REPROBUILD_BIN or CODETRACER_REPROBUILD_REPO_PATH, or put repro on PATH." >&2
		fi
		exit 127
	fi
	ct_repro_version="$("$repro_bin" --version 2>/dev/null | head -n 1 || true)"
	echo "build-once: repro: $repro_bin ($ct_repro_origin): ${ct_repro_version:-version unknown}" >&2

	# A `repro` TOO OLD FOR THIS BUILD IS REFUSED, NEVER REPLACED.
	#
	# A repro older than $ct_min_repro_version reads interface envelopes only
	# up to v34 (reprobuild 0.2.31 was the first release to read v35), which
	# is older than the envelope the recipe's reprobuild tree writes, so it
	# fails deep in the recipe read. It usually comes from a cached dev-shell
	# profile written before the pin moved (the .direnv/flake-profile-*.rc
	# described above). It is refused here, before anything is built, and the
	# remedy is printed.
	#
	# Nothing is put in its place. This check used to swap the chosen repro
	# for whichever /nix/store/*-reprobuild-0.2.* had the highest number in
	# its name: a store path picked by its name, which is not the pinned
	# build and need not be the one the dev shell puts on PATH even when the
	# versions agree. And it read only the third dot-separated field of
	# `repro --version`'s second word, as the N of 0.2.N: a version with no
	# number there -- a development build's, the stubs the build-once tests
	# choose -- counted as 0.2.0, and so did 0.3.0 and 1.0.0, and each was
	# discarded for that store path.
	#
	# So only a version that can be read is judged: the first line of
	# `--version` as `<name> MAJOR.MINOR.PATCH`, optionally with a semver
	# pre-release (`-…`) or build (`+…`) suffix (https://semver.org/),
	# compared as three numbers. A repro that prints anything else runs as
	# named, and the line above shows what it printed. REPROBUILD_BIN is an
	# explicit choice and is taken as given. Windows has no Nix dev shell to
	# supply the pinned repro, so neither the cause nor the remedy applies
	# there, and it is not checked.
	# scripts/test-build-once-repro-selection.sh
	ct_min_repro_version="0.2.30"

	# The version a first line of `repro --version` reports, as
	# MAJOR.MINOR.PATCH in plain decimal, or nothing when it does not have
	# the form described above.
	ct_repro_reported_version() {
		local re='^[^[:space:]]+[[:space:]]+([0-9]+)\.([0-9]+)\.([0-9]+)([-+][^[:space:]]*)?([[:space:]]|$)'
		[[ $1 =~ $re ]] || return 0
		echo "$((10#${BASH_REMATCH[1]})).$((10#${BASH_REMATCH[2]})).$((10#${BASH_REMATCH[3]}))"
	}

	# Succeed when MAJOR.MINOR.PATCH version $1 is older than version $2.
	ct_version_older() {
		local -a have want
		local i
		IFS=. read -r -a have <<<"$1"
		IFS=. read -r -a want <<<"$2"
		for i in 0 1 2; do
			if [ "${have[i]}" -ne "${want[i]}" ]; then
				[ "${have[i]}" -lt "${want[i]}" ]
				return
			fi
		done
		return 1
	}

	if [ "$ct_repro_origin" != REPROBUILD_BIN ] && [ "$ct_reprobuild_host" != windows ]; then
		ct_repro_semver="$(ct_repro_reported_version "$ct_repro_version")"
		if [ -n "$ct_repro_semver" ] && ct_version_older "$ct_repro_semver" "$ct_min_repro_version"; then
			echo "Error: $repro_bin ($ct_repro_origin) is repro $ct_repro_semver; this build requires repro $ct_min_repro_version or newer." >&2
			echo "Run the build in a fresh dev shell (nix develop), whose PATH carries the pinned repro (a cached profile written before the pin moved still names an older one), or set REPROBUILD_BIN to the repro you mean to run." >&2
			exit 1
		fi
	fi

	if [ -n "$reprobuild_root" ]; then
		export REPROBUILD_SOURCE_ROOT="$reprobuild_root"
		export CODETRACER_REPROBUILD_REPO_PATH="${CODETRACER_REPROBUILD_REPO_PATH:-$reprobuild_root}"
	fi

	# Point the fs-snoop process monitor at the shim library that ships
	# next to the repro binary. repro normally finds librepro_monitor_shim
	# via getAppDir()/../lib, but the daemon-hosted build runs through a
	# relocated `repro-daemon` copy under ~/.local/state/repro/daemon/, whose
	# appDir has no sibling lib/ — so without an explicit path every monitored
	# action aborts with "cannot find librepro_monitor_shim". The daemon
	# inherits this env var from `repro build`, and the fs-snoop resolver
	# honours REPRO_MONITOR_SHIM_LIB ahead of the appDir probes (see
	# reprobuild libs/repro_monitor_depfile/.../fs_snoop.nim). Only set it
	# when we can actually locate the co-located shim and the caller hasn't
	# pinned one already.
	if [ -z "${REPRO_MONITOR_SHIM_LIB:-}" ]; then
		case "$ct_reprobuild_host" in
		darwin) ct_shim_name="librepro_monitor_shim.dylib" ;;
		windows) ct_shim_name="librepro_monitor_shim.dll" ;;
		*) ct_shim_name="librepro_monitor_shim.so" ;;
		esac
		ct_repro_bin_dir="$(cd "$(dirname "$repro_bin")" && pwd)"
		for ct_shim_candidate in \
			"$ct_repro_bin_dir/../lib/$ct_shim_name" \
			"$ct_repro_bin_dir/$ct_shim_name"; do
			if [ -f "$ct_shim_candidate" ]; then
				# Declare and assign separately so the command substitution's
				# exit status is not masked by ``export`` (shellcheck SC2155).
				ct_shim_dir="$(cd "$(dirname "$ct_shim_candidate")" && pwd)"
				ct_shim_abs="$ct_shim_dir/$(basename "$ct_shim_candidate")"
				export REPRO_MONITOR_SHIM_LIB="$ct_shim_abs"
				break
			fi
		done
	fi

	# The codetracer reprobuild build is nix-provisioned, so mirror the
	# pure-nix package build (nix/packages/default.nix) for the db-backend
	# cargo crate's build scripts instead of letting them re-enter a nested
	# ``direnv exec`` / ``nix develop``:
	#   * CODETRACER_DB_BACKEND_SKIP_DIRENV=1 makes
	#     src/db-backend/build.rs::regenerate_c invoke ``bash`` directly. The
	#     default POSIX path spawns ``direnv exec <native-recorder> bash
	#     build_native_api.sh``, which re-enters a full ``nix develop`` of the
	#     native-recorder flake *inside* the fs-snoop sandbox — minutes-long
	#     on first run and fragile under process monitoring.
	#   * CODETRACER_TRACE_FORMAT_NIM_SKIP_NIMBLE_INSTALL=1 keeps
	#     codetracer_trace_writer_nim's build.rs from running a network
	#     ``nimble install``.
	#   * CT_EMULATOR_EXTRA_NIM_PATHS / CODETRACER_TRACE_FORMAT_NIM_EXTRA_PATHS
	#     inject codetracer's vendored ``stew`` tree and the standalone
	#     ``results`` package (``libs/nim-result``) so their ``nim c`` resolves
	#     ``results`` / ``stew`` without a nimble package store. The standalone
	#     package must be on the path, and LAST: Nim gives the most recently
	#     added ``--path`` precedence, and ``libs/nim-stew/stew`` carries an
	#     older ``results.nim`` whose ``unsafeError`` is declared
	#     ``[T, E: not void]`` and so does not match the ``Result[void, E]``
	#     values codetracer-trace-format-nim uses. Without it the trace
	#     writer's archive fails with "undeclared field: 'unsafeError' for type
	#     results.Result [type declared in libs/nim-stew/stew/results.nim]".
	#     (The removed Linux tup branch appended it; this one did not, so a
	#     macOS build-once failed there.)
	# Windows skips direnv unconditionally in build.rs and sets up Nim via
	# env.ps1, so leave that branch untouched.
	if [ "$ct_reprobuild_host" != "windows" ]; then
		export CODETRACER_DB_BACKEND_SKIP_DIRENV="${CODETRACER_DB_BACKEND_SKIP_DIRENV:-1}"
		export CODETRACER_TRACE_FORMAT_NIM_SKIP_NIMBLE_INSTALL="${CODETRACER_TRACE_FORMAT_NIM_SKIP_NIMBLE_INSTALL:-1}"
		if [ -z "${CT_EMULATOR_EXTRA_NIM_PATHS:-}" ] && [ -d "$PWD/libs/nim-stew/stew" ]; then
			ct_nim_paths_lib="$PWD/libs/nim-stew/stew:$PWD/libs/nim-stew:$PWD/libs/nim-result"
			export CT_EMULATOR_EXTRA_NIM_PATHS="$ct_nim_paths_lib"
			export CODETRACER_TRACE_FORMAT_NIM_EXTRA_PATHS="${CODETRACER_TRACE_FORMAT_NIM_EXTRA_PATHS:-$ct_nim_paths_lib}"
		fi
	fi

	# THE BUILD'S RESOURCE BUDGET IS THE HOST'S, NOT THIS SCRIPT'S.
	#
	# This script used to start a private `runquotad` on a private socket with
	# a budget of its own (8 CPUs, 16 GiB), and stop it at exit. That made the
	# budget a property of one invocation: two concurrent builds, or a build
	# beside a test run, each admitted against a whole budget of their own and
	# together overran the machine while each believed itself within it. A
	# resource coordinator is only useful with a view of the whole host.
	#
	# So the script starts nothing and owns nothing. `repro` finds the daemon
	# itself, in this order (the RunQuota endpoint discovery):
	#   1. RUNQUOTA_SOCKET, when set: an explicit endpoint, which wins. CI and
	#      the tests point it at a daemon they run.
	#   2. The host's service, when one is provisioned.
	#   3. Otherwise the invoking user's shared per-user daemon, which `repro`
	#      starts on first use, every later invocation of that user adopts, and
	#      which exits by itself after an idle period.
	# When none of these is possible (no `runquotad` installed), `repro` runs
	# the build without admission and says so in its own diagnostics; this
	# script does not paper over that by inventing a budget.
	#
	# The budget therefore belongs to the host's configuration: change it with
	# `runquota config set machine.cpu_milli N` (and `machine.memory_bytes`),
	# not with environment variables of this script. The former
	# CODETRACER_RUNQUOTA_CPU_MILLI / CODETRACER_RUNQUOTA_MEMORY_BYTES /
	# RUNQUOTAD_BIN knobs configured the private daemon and no longer exist.
	if [ -n "${RUNQUOTA_SOCKET:-}" ]; then
		echo "build-once: runquota: using the endpoint in RUNQUOTA_SOCKET ($RUNQUOTA_SOCKET)" >&2
	else
		echo "build-once: runquota: no RUNQUOTA_SOCKET; repro adopts the host's daemon, or starts the shared per-user one" >&2
	fi

	# macOS-only: pick up the system SDK path so cargo's cc-rs and the
	# Nim compiler can resolve `<sys/...>` includes when invoked outside
	# the `nix develop` shell.
	if [ "$ct_reprobuild_host" = "darwin" ] && [ -z "${SDKROOT:-}" ]; then
		sdkroot="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
		if [ -n "$sdkroot" ]; then
			export SDKROOT="$sdkroot"
		fi
	fi

	# macOS / Linux Nix path: realize node_modules via the flake when the
	# tree hasn't run `yarn install` yet. Windows installs node_modules via
	# env.ps1's `Ensure-NodeTooling`, so this fallback is a no-op there.
	if { [ "$ct_reprobuild_host" = "darwin" ] || [ "$ct_reprobuild_host" = "linux" ]; } &&
		[ ! -e node_modules ] && command -v nix >/dev/null 2>&1; then
		node_modules_drv="$(nix build --no-link --print-out-paths .#node-modules-derivation 2>/dev/null || true)"
		if [ -n "$node_modules_drv" ] && [ -d "$node_modules_drv/bin/node_modules" ]; then
			ln -s "$node_modules_drv/bin/node_modules" node_modules
		fi
	fi

	if { [ "$ct_reprobuild_host" = "darwin" ] || [ "$ct_reprobuild_host" = "linux" ]; } &&
		command -v nix >/dev/null 2>&1; then
		# clingo is Reprobuild's ASP solver: repro_solver dlopen()s
		# ``libclingo.{dylib,so}`` by leaf name at runtime (see
		# ``libs/repro_solver/src/repro_solver/clingo_bindings.nim``), and
		# that dlopen also happens inside the ``extract_runner`` helper that
		# ``repro`` compiles and spawns to load the project interface. Neither
		# ``repro`` nor that helper links clingo, so the shared library must be
		# discoverable via the platform run-time loader path (``DYLD_LIBRARY_PATH``
		# on macOS, ``LD_LIBRARY_PATH`` on Linux) for both the parent and its
		# children. The same paths also feed ``LIBRARY_PATH`` so the codetracer
		# native binaries' ``-lssl/-lcrypto/-lsqlite3/-lpcre/-lzip`` link step
		# resolves outside a full ``nix develop`` shell. clingo is a
		# single-output derivation so it has no ``.out`` attribute.
		#
		# Windows provisions clingo.dll via `non-nix-build/windows/
		# ensure-clingo.ps1` (downloads the conda-forge bundle), and env.ps1
		# puts its bin dir on PATH so the Win32 loader resolves it.
		native_lib_roots="$(nix build --no-link --print-out-paths \
			nixpkgs#openssl.out nixpkgs#sqlite.out nixpkgs#pcre.out nixpkgs#libzip.out \
			nixpkgs#zstd.dev nixpkgs#zstd.out nixpkgs#clingo \
			2>/dev/null || true)"
		if [ -n "$native_lib_roots" ]; then
			while IFS= read -r root; do
				if [ -d "$root/lib" ]; then
					export LIBRARY_PATH="$root/lib${LIBRARY_PATH:+:$LIBRARY_PATH}"
					# ONLY clingo goes on the run-time loader path.
					#
					# LIBRARY_PATH above is what the `-lssl/-lcrypto/-lsqlite3/
					# -lpcre/-lzip` LINK step needs, and it is consulted only by
					# the compiler driver. DYLD_LIBRARY_PATH / LD_LIBRARY_PATH are
					# different: they OVERRIDE, by leaf name, the library every
					# already-linked binary recorded for itself -- for this process
					# and every child.
					#
					# These roots come from `nixpkgs#...`, i.e. the USER'S FLAKE
					# REGISTRY, which is a different pin from the one the dev shell
					# and reprobuild's provisioned tools were built against. Putting
					# that openssl ahead of everything made `cargo` (whose
					# curl -> ngtcp2 chain is linked against a NEWER openssl) abort
					# before `main`:
					#
					#   dyld: Symbol not found: _SSL_set_quic_tls_cbs
					#     Referenced from: .../ngtcp2-1.17.0/lib/libngtcp2_crypto_ossl.dylib
					#     Expected in:     .../openssl-3.4.3/lib/libssl.3.dylib
					#
					# which failed `backend-session-manager-cargo` and
					# `db-replay-server-cargo` with exit -1 and left NO
					# `src/build-debug` output at all. Removing just that one entry
					# turns the same `cargo --version` back into a clean exit 0.
					#
					# clingo is the one library that genuinely needs run-time
					# discovery: `repro_solver` dlopen()s `libclingo.{dylib,so}` by
					# LEAF NAME (nothing links it), so it cannot be found any other
					# way. Everything else here is a link-time dependency only.
					case "$root" in
					*clingo*)
						if [ "$ct_reprobuild_host" = "darwin" ]; then
							export DYLD_LIBRARY_PATH="$root/lib${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}"
						else
							export LD_LIBRARY_PATH="$root/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
						fi
						;;
					esac
				fi
				if [ -d "$root/include" ]; then
					export C_INCLUDE_PATH="$root/include${C_INCLUDE_PATH:+:$C_INCLUDE_PATH}"
					export NIX_CFLAGS_COMPILE="-isystem $root/include${NIX_CFLAGS_COMPILE:+ $NIX_CFLAGS_COMPILE}"
				fi
			done <<<"$native_lib_roots"
		fi
	fi

	# Default tool-provisioning differs by host: macOS uses Nix
	# (cakNix adapter pulls every `uses:` entry from /nix/store);
	# Windows uses Scoop — the reprobuild stdlib package files at
	# libs/repro_dsl_stdlib/packages/<tool>.nim carry per-tool
	# `scoopApp(bucket = "main", app = "...", preferredVersion =
	# ">=...")` entries that drive a real `scoop install bucket/app`
	# for every uses: selector that isn't already on disk.
	case "$ct_reprobuild_host" in
	darwin) ct_tool_provisioning_default="nix" ;;
	windows) ct_tool_provisioning_default="scoop" ;;
	*) ct_tool_provisioning_default="nix" ;;
	esac

	# A refusal (an unreadable lock schema, say) names what it could not read
	# but not which tool was reading, so name the tool here.
	#
	# `repro watch` takes a narrower set of flags than `repro build`: it refuses
	# `--progress`, `--write-diagnostics` and `--log` outright ("unsupported
	# watch flag: --progress=bar-line", measured against the reprobuild 9dbf4e710d
	# pin), so those go to a build only and a watch gets the provisioning flag
	# alone (and no `--lock`, see above).
	ct_repro_status=0
	ct_repro_flags=(
		"--tool-provisioning=${CODETRACER_REPROBUILD_TOOL_PROVISIONING:-$ct_tool_provisioning_default}"
	)
	if [ "${CODETRACER_REPROBUILD_COMMAND:-build}" = build ]; then
		ct_repro_flags+=(
			"--progress=${CODETRACER_REPROBUILD_PROGRESS:-bar-line}"
			"--write-diagnostics=${CODETRACER_REPROBUILD_DIAGNOSTICS:-.repro/build/reprobuild/build-diagnostics.log}"
			"--log=${CODETRACER_REPROBUILD_LOG:-quiet}"
		)
	fi
	"$repro_bin" "${CODETRACER_REPROBUILD_COMMAND:-build}" "${ct_repro_targets[@]}" \
		${ct_lock_args[@]+"${ct_lock_args[@]}"} \
		"${ct_repro_flags[@]}" || ct_repro_status=$?
	if [ "$ct_repro_status" != 0 ]; then
		echo "build-once: repro ${CODETRACER_REPROBUILD_COMMAND:-build} exited $ct_repro_status; the tool was $repro_bin ($ct_repro_origin): ${ct_repro_version:-version unknown}" >&2
		exit "$ct_repro_status"
	fi
	# post-build-setcap.sh re-applies BPF capabilities (cap_bpf +
	# cap_perfmon + cap_dac_read_search) to the freshly built ct binary
	# via the codetracer-setcap helper. It is Linux-only functionality, but the
	# script self-guards (no-ops when codetracer-setcap is absent or
	# passwordless sudo is unavailable), so it is safe to call on macOS
	# too. Windows has no Linux setcap concept, so skip it there.
	# A build of one part of the tree that is not the product (the StoryBook's
	# stylesheets and public resources,
	# `scripts/build-storybook-recipe-outputs.sh`) builds no `ct`, so the
	# three steps below, which set capabilities on `bin/ct`, refuse a `ct`
	# that cannot start and stamp the Electron bundle, have nothing to act on:
	# run after `.#frontend-styles` they failed a build that had succeeded,
	# because the tree held no `ct` at all. The caller that builds such a part
	# says so with CODETRACER_REPROBUILD_PARTIAL=1; nothing else sets it, so
	# every product build still runs all three.
	if [ "${CODETRACER_REPROBUILD_PARTIAL:-0}" = 1 ]; then
		echo "build-once: built ${ct_repro_targets[*]} only (CODETRACER_REPROBUILD_PARTIAL=1); the product checks on bin/ct are not run" >&2
		exit 0
	fi
	if [ "$ct_reprobuild_host" = "linux" ] || [ "$ct_reprobuild_host" = "darwin" ]; then
		scripts/post-build-setcap.sh "$ct_repro_out_root/bin/ct"
	fi
	# A build that exits 0 having produced a `ct` that cannot start is the
	# defect this check ends. See scripts/require-runtime-assets.sh.
	"${BASH:-bash}" "$SCRIPT_DIR/require-runtime-assets.sh" "$ct_repro_out_root"

	# THE FRESHNESS STAMP, as the build's last act.
	#
	# `require-runtime-assets.sh` above answers "can this bundle start?".
	# This answers the other half — "is this bundle of the sources that are
	# here now?" — and the two are not substitutes. The bundle is gitignored
	# build-once output: it survives every branch switch, every rebase and
	# every worktree copy, because nothing in git's model touches it. It is
	# stale by default rather than by accident.
	#
	# Measured 2026-10-12: PLAT-37's two capture lanes published a parity
	# reading over a GPUI binary and an Electron bundle **127 commits
	# apart**, and eleven findings were raised against the pair. Neither lane
	# could have detected it, because neither artefact carried a statement of
	# what it was built from. `ci/test/plat37-macos-electron-capture.sh` now
	# REFUSES to capture through an unstamped bundle, so this write is what
	# keeps that lane runnable.
	#
	# A stamp failure does NOT fail the build: the bundle is good and runnable
	# either way, and taking a working build away over a provenance record
	# would be the wrong trade. It warns, and the lane's refusal is what
	# carries the consequence.
	# shellcheck source=ci/lib/build-freshness.sh
	. "$CT_ROOT/ci/lib/build-freshness.sh"
	bf_electron_write_stamp "$CT_ROOT" "$CT_ROOT/$ct_repro_out_root" || {
		echo "WARNING: the bundle was built but could not be stamped." >&2
		echo "  It will run, but ci/test/plat37-macos-electron-capture.sh" >&2
		echo "  will refuse to capture through it, by design." >&2
	}
	exit 0
fi
