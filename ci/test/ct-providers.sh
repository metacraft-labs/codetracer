#!/usr/bin/env bash
# =============================================================================
# Cross-language ct_test provider gate.
#
# Compiles and runs the ct_test provider suites that exercise real external
# toolchains and recorders (C/C++ GoogleTest/Catch2/CTest, M11 native
# languages, M12 fallback languages, JavaScript, Ruby) plus the framework gate
# tests. This is the cross-language counterpart of ci/test/m16-release-gate.sh,
# which runs the toolchain-light provider matrix.
#
# Recorder-build policy (see
# codetracer-specs/Working-with-the-CodeTracer-Repos.md, Part 2 "Self-Contained
# Binaries with Sibling Detection"): recorders are built in their own sibling
# repos via that repo's pinned dev shell (`direnv exec <repo> just build`) and
# surfaced on PATH / via the documented env vars by scripts/detect-siblings.sh.
# This script drives those builds through scripts/build-siblings.sh, which is
# the shared `direnv exec`-based builder. A required sibling that is absent or
# whose build fails is reported loudly and (unless CT_PROVIDERS_ALLOW_MISSING=1)
# fails the gate — recorder-dependent recording tests must never be skipped
# silently.
#
# CI: the `ct-test-providers` job in .github/workflows/codetracer.yml runs this
# script. That job checks the three recorder siblings out through setup-dev-env
# at workspace-lock-pinned revisions and `direnv allow`s them, then invokes
# `just test-ct-providers` with neither CT_PROVIDERS_SKIP_SIBLINGS nor
# CT_PROVIDERS_ALLOW_MISSING set — a missing or unbuildable recorder fails the
# job. The job is listed in ci/verdict/required-jobs.txt, so a run that skips it
# is reported as lost coverage.
#
# Run this from inside the codetracer dev shell (which provides nim plus the
# gtest/catch2/cmake/ninja toolchain and the CT_TEST_CC/CT_TEST_CXX +
# CMAKE_PREFIX_PATH the C/C++ providers need):
#
#   nix develop '.?submodules=1' --command bash ci/test/ct-providers.sh
#   # or, equivalently:
#   just test-ct-providers
#
# Environment:
#   CT_NIM_CACHE_ROOT          — nim nimcache root (default: per-checkout, see ci/lib/nim-cache-root.sh).
#   CT_PROVIDERS_SKIP_SIBLINGS=1 — do not (re)build sibling recorders; run the
#                                  provider tests against whatever is already
#                                  detected. Use when the recorders are known to
#                                  be built already.
#   CT_PROVIDERS_ALLOW_MISSING=1 — treat a missing/failed required sibling
#                                  recorder build as a warning instead of a hard
#                                  error (the recording tests will then fail
#                                  loudly when they run, which is the honest
#                                  outcome — they are never skipped).
# =============================================================================

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=ci/lib/nim-cache-root.sh
# shellcheck disable=SC1091 # resolved at runtime from the checkout root
source "${repo_root}/ci/lib/nim-cache-root.sh"
cd "$repo_root"

cache_root="$(ct_nim_cache_root "${repo_root}")"
mkdir -p "$cache_root"

# ---------------------------------------------------------------------------
# Step 1 — build the sibling recorders the recording tests depend on.
#
# The native (ct-mcr), JavaScript and Ruby recorders back the M11 native /
# JS node:test / Ruby CTFS recording assertions. They are built in their own
# sibling repos through scripts/build-siblings.sh (which uses `direnv exec` so
# each repo's flake pins its toolchain). build-siblings.sh prints a per-repo
# PASS/SKIP/MISSING/FAIL summary and exits non-zero if any required build
# fails.
# ---------------------------------------------------------------------------
required_siblings=(codetracer-native-recorder codetracer-js-recorder codetracer-ruby-recorder)

if [[ ${CT_PROVIDERS_SKIP_SIBLINGS:-0} == "1" ]]; then
	echo "ct-providers: skipping sibling recorder builds (CT_PROVIDERS_SKIP_SIBLINGS=1)"
else
	echo "ct-providers: building sibling recorders (native, js, ruby) via direnv exec"
	# Build only the recorders this gate needs; --only matches on the logical
	# key, so we run build-siblings.sh once per recorder to get a clear
	# per-recorder result and a precise non-zero exit on failure.
	missing_or_failed=()
	for sibling in "${required_siblings[@]}"; do
		if [ ! -d "../$sibling" ]; then
			echo "ct-providers: ERROR: required sibling '$sibling' is not checked out at ../$sibling" >&2
			missing_or_failed+=("$sibling (not checked out)")
			continue
		fi
		if ! bash scripts/build-siblings.sh --only "$sibling"; then
			missing_or_failed+=("$sibling (build failed)")
		fi
	done

	if [ ${#missing_or_failed[@]} -gt 0 ]; then
		echo "" >&2
		echo "ct-providers: the following required recorder siblings are unavailable:" >&2
		for entry in "${missing_or_failed[@]}"; do
			echo "  - $entry" >&2
		done
		echo "  The recorder-dependent recording tests below will FAIL (not skip)." >&2
		if [[ ${CT_PROVIDERS_ALLOW_MISSING:-0} != "1" ]]; then
			echo "ct-providers: aborting (set CT_PROVIDERS_ALLOW_MISSING=1 to run the tests anyway)." >&2
			exit 1
		fi
		echo "ct-providers: continuing because CT_PROVIDERS_ALLOW_MISSING=1." >&2
	fi
fi

# `ct test` takes no recorder from a checkout in or beside the project, so the
# native and the JavaScript one built above are named by their variables (the
# Ruby suite names its own). The dev shell names the native one too, but only
# if it was built before the shell was entered. A value from outside is kept.
native_cli="$(dirname "$repo_root")/codetracer-native-recorder/ct_cli/ct_cli"
if [ -z "${CODETRACER_CT_MCR_CMD:-}" ] && [ -x "$native_cli" ]; then
	export CODETRACER_CT_MCR_CMD="$native_cli"
fi
echo "ct-providers: native recorder: ${CODETRACER_CT_MCR_CMD:-none; m11_native_languages_test will fail}"

# The JavaScript one is a program that runs the sibling's CLI through node.
js_cli="$(dirname "$repo_root")/codetracer-js-recorder/packages/cli/dist/index.js"
if [ -z "${CODETRACER_JS_RECORDER_PATH:-}" ] && [ -f "$js_cli" ]; then
	js_recorder="$cache_root/ct-providers-js-recorder/codetracer-js-recorder"
	mkdir -p "$(dirname "$js_recorder")"
	printf '#!/bin/sh\nexec node %q "$@"\n' "$js_cli" >"$js_recorder"
	chmod 755 "$js_recorder"
	export CODETRACER_JS_RECORDER_PATH="$js_recorder"
fi
echo "ct-providers: JavaScript recorder: ${CODETRACER_JS_RECORDER_PATH:-none; js_providers_test will fail}"

# ---------------------------------------------------------------------------
# Step 2 — compile + run each provider suite.
#
# Mirrors m16-release-gate.sh's run_nim_test helper: `nim c -r` with a
# per-suite nimcache so reruns are incremental. The codetracer dev shell's
# config.nims / nim.cfg resolve the runquota_process import paths.
# ---------------------------------------------------------------------------
run_nim_test() {
	local file="$1"
	local name
	name="$(basename "$file" .nim)"
	echo "ct-providers: running $file"
	nim c -r --hints:off --warnings:off --threads:on \
		--nimcache:"$cache_root/ct-providers-${name}" \
		-o:"$cache_root/ct-providers-${name}-bin" \
		"$file"
}

echo "ct-providers: running cross-language provider suites"
run_nim_test src/ct_test/cpp_providers_test.nim
run_nim_test src/ct_test/m11_native_languages_test.nim
run_nim_test src/ct_test/m12_fallback_languages_test.nim
# Noir. `nargo` comes from `ourPkgs.noir` in nix/shells/ci-base.nix, which the
# default dev shell composes, so this suite needs no sibling checkout — but it
# DOES need the dev shell, which is why it is here and not in the
# toolchain-light m16 gate. The suite hard-requires `nargo` on PATH and fails
# (never skips) without it, matching this gate's stated policy.
run_nim_test src/ct_test/noir_providers_test.nim
run_nim_test src/ct_test/js_providers_test.nim
run_nim_test src/ct_test/ruby_providers_test.nim
# The Nim provider's build-and-ask path: `ct test` builds Nim test sources with
# the dev shell's `nim` and runs them through their tests entry. Its fixtures
# compile against two siblings, nim-entrypoints and reprobuild's
# `libs/ct_test_unittest_parallel` (or $ENTRYPOINTS_SRC and
# $CT_TEST_UNITTEST_PARALLEL_SRC); a missing or too old one fails the suite
# with the remedy, it never skips.
run_nim_test src/ct_test/cs_m14_ct_test_collects_through_entry_test.nim
# The same path over one of this repository's own `std/unittest` test files,
# which the dev shell's fork `std/unittest` makes answer the tests entry.
run_nim_test src/ct_test/ct_test_collects_own_unittest_test.nim
# Every test of this repository's own suites stands alone under that per-test
# run: no test reads an assertion tally other tests filled (the tally is a
# whole-run check, src/common/assertion_tally.nim).
run_nim_test src/ct_test/ct_test_runs_each_own_test_alone_test.nim

echo "ct-providers: running framework gate suites"
run_nim_test src/ct_test/contracts_test.nim
run_nim_test src/ct_test/discovery_test.nim
# The orchestration suite owns the `test run` worker pool, including the
# high-thread-count worker-heap hand-off guard (it re-execs itself in a child
# process and asserts the child's exit status). It needs no external toolchain.
#
# Run with glibc's retired-thread-stack cache disabled, scoped to this one
# invocation. The guarded regression writes into a dead thread's TLS at *every*
# thread count; only whether the page is still mapped decides whether the process
# dies, and glibc's default 40 MiB cache keeps 20 of Nim's 2 MiB thread stacks
# mapped. Left at the default, this guard silently depends on three unrelated
# numbers holding still — glibc's cache size, Nim's ThreadStackSize, and the
# suite's unit count staying above 21 (it runs min(threads, units) workers). Move
# any one of them and the guard stops guarding while still reporting success.
# With the cache gone the illegal write is fatal at the very first worker.
#
# That makes this gate deliberately stricter than production: an unmapped stack
# can only expose a latent use-after-free, never invent one, so a failure seen
# only here is a real bug in the code under test, not a gate artifact.
#
# The suite still makes its own unamplified 32-worker run, and that is what
# proves the shipping configuration safe; the tunable is an amplifier on top of
# it, not a replacement for it. Not exported script-wide on purpose: it is
# glibc-only (a silent no-op on musl and macOS) and disabling the cache slows
# down every thread-creating process.
GLIBC_TUNABLES=glibc.pthread.stack_cache_size=0 \
	run_nim_test src/ct_test/run_orchestration_test.nim
run_nim_test src/ct_test/release_gate_test.nim

echo "ct-providers: all provider suites passed"
