#!/usr/bin/env bash
# =============================================================================
# Contract: `scripts/build-once.sh` takes CLI_SPEC_SRC from the checkout it is
# building ($CT_ROOT/libs/nim-cli-spec/src), never from a checkout that merely
# happens to be called `codetracer` beside it, and keeps a value the caller set.
#
# Why: CLI_SPEC_SRC decides which clispec io-mon's CLI compiles against inside
# the `ct-io-mon` action (io-mon's config.nims and scripts/build-io-mon.sh both
# read it). It used to be `<workspace>/codetracer/libs/nim-cli-spec/src`. From a
# worktree, that is a different checkout's submodule, and on 2026-12-05 it was
# old enough to lack clispec's generated `printHelp`: the build failed with
# "attempting to call undeclared routine: 'printHelp'" while the worktree's own
# submodule held the pinned clispec.
#
# How: the sibling-source export block is cut out of build-once.sh (from the
# `_ct_workspace_root=` line to the end of the CLI_SPEC_SRC block) and run
# against a scratch workspace with two checkouts, `codetracer` (the decoy) and
# `wt` (the one being built), each with its own libs/nim-cli-spec/src.
#
# Falsifying mutation: put `CLI_SPEC_SRC:codetracer/libs/nim-cli-spec` back in
# the loop (or point the block at "$_ct_workspace_root/codetracer/...") and
# check 1 fails, naming the decoy path.
# Vacuity guard: the cut block must be non-empty and must mention CLI_SPEC_SRC,
# so a rename cannot turn this into a pass that tests nothing.
# Negative control: with CT_ROOT pointing at the decoy itself, the decoy's path
# is the right answer, so the check is not merely "never that string".
# No mocks: the real script text runs in a real bash over a real directory tree.
# =============================================================================
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
script="$repo_root/scripts/build-once.sh"

block="$(awk '
	/^_ct_workspace_root=/ { on = 1 }
	on { print }
	on && /^if \[ -z "\$\{CLI_SPEC_SRC:-\}" \]/ { cli = 1 }
	on && cli && /^fi$/ { exit }
' "$script")"

fail() {
	echo "build-once-cli-spec-src-test: FAIL: $*" >&2
	exit 1
}

# Vacuity guard.
[ -n "$block" ] || fail "could not find the sibling-source export block in $script"
grep -q 'CLI_SPEC_SRC' <<<"$block" || fail "the export block no longer mentions CLI_SPEC_SRC"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/ws/codetracer/libs/nim-cli-spec/src" "$tmp/ws/wt/libs/nim-cli-spec/src"
ws="$(cd "$tmp/ws" && pwd)"

# Runs the block with CT_ROOT=$1 and an optional caller value $2, and prints
# the CLI_SPEC_SRC it leaves.
run_block() {
	# shellcheck disable=SC2016 # expanded by the inner bash, after the block
	env -i PATH="$PATH" CT_ROOT="$1" ${2:+CLI_SPEC_SRC="$2"} \
		bash -c "set -euo pipefail; $block"$'\n''printf "%s" "${CLI_SPEC_SRC:-}"'
}

# 1. A worktree beside a checkout named `codetracer` takes its own submodule.
got="$(run_block "$ws/wt")"
[ "$got" = "$ws/wt/libs/nim-cli-spec/src" ] ||
	fail "from a worktree, CLI_SPEC_SRC=$got (expected $ws/wt/libs/nim-cli-spec/src)"

# 2. Negative control: building the checkout called `codetracer` takes its own.
got="$(run_block "$ws/codetracer")"
[ "$got" = "$ws/codetracer/libs/nim-cli-spec/src" ] ||
	fail "from the codetracer checkout, CLI_SPEC_SRC=$got"

# 3. A value the caller set is left alone.
got="$(run_block "$ws/wt" /caller/clispec/src)"
[ "$got" = /caller/clispec/src ] || fail "a caller's CLI_SPEC_SRC was replaced by $got"

# 4. No submodule checked out: nothing is exported.
rm -rf "$ws/wt/libs"
got="$(run_block "$ws/wt")"
[ -z "$got" ] || fail "with no libs/nim-cli-spec/src, CLI_SPEC_SRC=$got"

echo "build-once-cli-spec-src-test: ok"
