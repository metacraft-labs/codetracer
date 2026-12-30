#!/usr/bin/env bash
# ci/test/stop-when-quiet-test.sh -- ci/lib/stop-when-quiet.sh passes a command's
# output and exit status on, ends one that has gone quiet and names what was
# running, and shows no argument of any process.
# shellcheck disable=SC2016 # the single-quoted commands are expanded by the inner shell
set -uo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
script="$root/ci/lib/stop-when-quiet.sh"
work="$(mktemp -d)" || exit 1
trap 'rm -rf "$work"' EXIT
export CT_QUIET_LOOK_SECONDS=1 CT_QUIET_MINUTE_SECONDS=3
failures=0
check() { # check NAME CONDITION...
	local name="$1"
	shift
	if "$@"; then echo "  [OK]   $name"; else
		echo "  [FAIL] $name"
		failures=$((failures + 1))
	fi
}
run() { # run ARG...: the script's output in $work/out, its status in $rc
	rc=0
	bash "$script" "$@" >"$work/out" 2>&1 || rc=$?
}
lacks() { ! grep -q -- "$1" "$work/out"; }
gone() { ! kill -0 "$(cat "$work/pid")" 2>/dev/null; }

run 1 bash -c 'echo one; echo two >&2; exit 7'
check "the command's exit status" [ "$rc" = 7 ]
check "its output" grep -qx one "$work/out"
check "its error output" grep -qx two "$work/out"

run 1 bash -c 'for i in 1 2 3 4 5 6; do echo "line $i"; sleep 1; done'
check "a command that keeps printing runs longer than the limit" [ "$rc" = 0 ]
check "to its last line" grep -qx 'line 6' "$work/out"

started=$SECONDS
run 1 bash -c 'echo begun; sleep 300 & echo $! >"$1"; wait; : planted-argument' name "$work/pid"
check "a quiet command ends with 124" [ "$rc" = 124 ]
check "within seconds here" [ $((SECONDS - started)) -lt 60 ]
check "what it printed before is there" grep -qx begun "$work/out"
# `sleep` can be a link to one program that holds all the core utilities.
check "its child is named" grep -qE '^ +(sleep|coreutils) \([0-9]+\)$' "$work/out"
check "its child has ended" gone
check "no argument is shown" lacks planted-argument

run 1 bash -c 'sleep 20 & echo done'
check "a child that outlives the command does not hold it" [ "$rc" = 0 ]

for bad in 0 x ""; do
	run "$bad" true
	check "'$bad' minutes are refused" [ "$rc" = 2 ]
done

if [ "$failures" -gt 0 ]; then
	echo "stop-when-quiet-test: $failures check(s) failed"
	exit 1
fi
echo "stop-when-quiet-test: all checks passed"
