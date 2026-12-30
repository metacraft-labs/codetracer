#!/usr/bin/env bash
# ci/test/isonim-editor-sibling-check-test.sh -- what
# scripts/isonim-editor-codetracer.sh says about the IsoNim checkout beside it.
#
# The editor instance is built from the sibling checkout, not from the locked
# revision, so a sibling older than repro.lock's revision gives compile errors
# that do not name the cause. The script stops for a full clone that lacks the
# revision, and warns and goes on when git cannot tell or the checkout was
# named with ISONIM_EDITOR_ROOT.
#
# The real script runs in a scratch workspace with real git checkouts. That
# workspace has no built styles, so a run that gets past the check stops at the
# next one, "no built styles": that message is how a case knows it went on.
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
script="$repo/scripts/isonim-editor-codetracer.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
unset ISONIM_EDITOR_ROOT GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
# A folder without a checkout of its own must not find one further up.
export GIT_CEILING_DIRECTORIES="$work"
g() { git -c user.name=test -c user.email=test@example.invalid -c commit.gpgsign=false -c protocol.file.allow=always "$@"; }

# The script only looks these up before the check; nothing here runs them.
mkdir -p "$work/bin"
for tool in nim node just; do
	printf '#!/bin/sh\nexit 97\n' >"$work/bin/$tool"
	chmod +x "$work/bin/$tool"
done

# IsoNim's history: old, then the locked revision, then a newer one.
origin="$work/origin"
g init -q "$origin"
mkdir -p "$origin/src/isonim/editor" "$origin/tools"
touch "$origin/src/isonim/editor/browser.nim" "$origin/tools/editor_server.py"
g -C "$origin" add -A
for name in old locked newer; do
	g -C "$origin" commit -q --allow-empty -m "$name"
	g -C "$origin" branch "$name"
done
locked="$(g -C "$origin" rev-parse locked)"

failures=0
cases=0
# run_case NAME EXPECTED WARNING ISONIM [LOCKED] -- EXPECTED is `stops` or
# `goes-on`; WARNING a text the output must hold, or `-` for no message at all
# about the checkout's age. NAMED=1 passes the checkout as ISONIM_EDITOR_ROOT.
run_case() {
	local name="$1" expected="$2" text="$3" checkout="$4" revision="${5-$locked}" ws output actual problem=""
	cases=$((cases + 1))
	ws="$work/ws-$cases"
	mkdir -p "$ws/codetracer/scripts"
	cp "$script" "$ws/codetracer/scripts/"
	printf 'packages = [\n  { name = "isonim-tui", revision = "%040d" },\n  { name = "isonim", coord_kind = "vcs", revision = "%s", integrity = "" },\n]\n' 0 "$revision" >"$ws/codetracer/repro.lock"
	local -a environment=(PATH="$work/bin:$PATH")
	if [ "${NAMED:-0}" = 1 ]; then
		environment+=(ISONIM_EDITOR_ROOT="$checkout")
	else
		mv "$checkout" "$ws/isonim"
	fi
	output="$(env "${environment[@]}" bash "$ws/codetracer/scripts/isonim-editor-codetracer.sh" 2>&1)" && problem="it exited 0"
	if grep -q 'has no built styles' <<<"$output"; then actual=goes-on; else actual=stops; fi
	[ "$actual" = "$expected" ] || problem="expected: $expected, but it $actual"
	if [ "$text" = - ]; then
		! grep -qE 'older than|cannot tell' <<<"$output" || problem="it complains about a good checkout"
	else
		grep -qF -- "$text" <<<"$output" || problem="the output does not say: $text"
	fi
	if [ -n "$problem" ]; then
		failures=$((failures + 1))
		printf 'FAIL: %s: %s\n%s\n' "$name" "$problem" "$output"
	else
		echo "ok: $name"
	fi
}
clone() { g clone -q --no-local "${@:3}" --branch "$2" "file://$origin" "$work/$1" 2>/dev/null; }

clone same locked
run_case "the locked revision passes" goes-on - "$work/same"
clone ahead newer
run_case "a checkout that is ahead passes" goes-on - "$work/ahead"
clone behind old
run_case "a full clone that is behind stops, naming the revision" stops "update it to $locked" "$work/behind"
clone never old --single-branch
run_case "a full clone that never fetched the revision stops" stops "update it to $locked" "$work/never"
clone shallow newer --depth 1
run_case "a shallow clone warns" goes-on "it is a shallow clone" "$work/shallow"
clone shallow-at-locked locked --depth 1
run_case "a shallow clone at the locked revision passes" goes-on - "$work/shallow-at-locked"
clone plain old
rm -rf "$work/plain/.git"
run_case "a folder that is no git checkout warns" goes-on "git cannot read it as a checkout" "$work/plain"
clone broken old
: >"$work/broken/.git/HEAD"
run_case "a checkout git fails on warns" goes-on "cannot tell whether" "$work/broken"
clone nolock newer
run_case "a lock without a revision warns" goes-on "repro.lock names no isonim revision" "$work/nolock" unknown
clone named old
NAMED=1 run_case "an old checkout named with ISONIM_EDITOR_ROOT warns" goes-on "update it to $locked" "$work/named"

[ "$cases" -eq 10 ] || {
	echo "FAIL: $cases cases ran, 10 expected"
	exit 1
}
[ "$failures" -eq 0 ] || {
	echo "FAIL: $failures of $cases cases"
	exit 1
}
echo "PASS: $cases cases"
