#!/usr/bin/env bash
# =============================================================================
# Contract: `scripts/build-once.sh` puts the crates of every cargo build in
# repro.nim into cargo's cache before it starts `repro`, whose actions have no
# network; it asks nobody when they are all there, and a failed fetch is
# reported without ending the build.
#
# How: `ct_fetch_crates` is cut out of build-once.sh and run in a real bash
# beside a `cargo` function that writes down its arguments. That stand-in is
# the only one: the real cargo would need the network.
#
# Falsifying mutations: drop a manifest from the list (check 1), drop
# `--offline` or `--locked` (checks 2 and 3), end on a failure (check 4), move
# the call behind `repro`, or never run it (check 5).
# Vacuity guard: the cut function and repro.nim's list must be non-empty.
# =============================================================================
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
script="$repo_root/scripts/build-once.sh"

fail() {
	echo "build-once-crates-test: FAIL: $*" >&2
	exit 1
}

fn="$(awk '/^\tct_fetch_crates\(\) \{$/ { on = 1 } on { print } on && /^\t\}$/ { exit }' "$script")"
[ -n "$fn" ] || fail "could not find ct_fetch_crates in $script"
wanted="$(sed -n 's/^ *manifestPath = "\(.*\)\/Cargo\.toml",\{0,1\}$/\1/p' "$repo_root/repro.nim" | sort -u)"
[ -n "$wanted" ] || fail "found no cargo manifestPath in repro.nim"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/tree"
while IFS= read -r crate; do
	mkdir -p "$tmp/tree/$crate"
	: >"$tmp/tree/$crate/Cargo.toml"
done <<<"$wanted"
# shellcheck disable=SC2016 # expanded by the inner bash
stub='cargo() {
	echo "$*" >>"$CALLS"
	case "$MODE $*" in
	present*) return 0 ;;
	missing*--offline*) return 101 ;;
	missing*) return 0 ;;
	*) return 101 ;;
	esac
}'

# run MODE: the calls go to $tmp/calls, what it prints to $tmp/out.
run() {
	: >"$tmp/calls"
	env -i PATH="$PATH" MODE="$1" CALLS="$tmp/calls" CT_ROOT="$tmp/tree" \
		bash -c "set -euo pipefail"$'\n'"$stub"$'\n'"$fn"$'\n''ct_fetch_crates; echo went on' >"$tmp/out" 2>&1
}

# 1. Everything is there: each manifest of repro.nim is looked at, offline only.
run present || fail "the fetch ended the build although every crate was there"
got="$(sed -n "s|.*--manifest-path $tmp/tree/\(.*\)/Cargo.toml\$|\1|p" "$tmp/calls" | sort)"
[ "$got" = "$wanted" ] || fail "fetched for: $got; repro.nim builds: $wanted"
# 2. ... and nothing is asked of the network.
! grep -v -e --offline "$tmp/calls" || fail "a fetch without --offline although every crate was there"

# 3. A crate is missing: a second, online fetch for each; every call is --locked.
run missing || fail "a missing crate ended the build"
[ "$(grep -vc -e --offline "$tmp/calls")" = "$(grep -c . <<<"$wanted")" ] || fail "no online fetch for a missing crate"
! grep -v -e --locked "$tmp/calls" || fail "a fetch that may change a lock file"

# 4. No network either: it says so and goes on.
run refused || fail "a failed fetch ended the build"
grep -q 'could not all be fetched' "$tmp/out" || fail "a failed fetch was not reported"
grep -qx 'went on' "$tmp/out" || fail "a failed fetch ended the build"

# 5. The call stands before the one that starts repro, and only a part build
#    leaves it out.
call="$(grep -nE '^[[:space:]]+ct_fetch_crates$' "$script" | cut -d: -f1 || true)"
# shellcheck disable=SC2016
start="$(grep -nF '"$repro_bin" "${CODETRACER_REPROBUILD_COMMAND:-build}"' "$script" | head -1 | cut -d: -f1 || true)"
[ -n "$call" ] && [ -n "$start" ] && [ "$call" -lt "$start" ] || fail "ct_fetch_crates (line ${call:-none}) does not run before repro (line ${start:-none})"
guarded="$(sed -n "$((call - 1)),$((call + 1))p" "$script")"
calls_with() { env -i PATH="$PATH" "$@" bash -c "set -euo pipefail; ct_fetch_crates() { echo called; }"$'\n'"$guarded"; }
[ "$(calls_with A=1)" = called ] || fail "an ordinary build fetches nothing"
[ -z "$(calls_with CODETRACER_REPROBUILD_PARTIAL=1)" ] || fail "a part build fetches crates it does not need"

echo "build-once-crates-test: ok"
