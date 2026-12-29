#!/usr/bin/env bash
# ci/test/ci-job-select-test.sh -- ci/ci-job-select.sh turns a filtered
# dispatch's selection into jobs and matrix legs, on the committed
# codetracer.yml. Needs yq and jq.
set -euo pipefail
cd "$(dirname "$0")/../.."
failures=0

# value KEY SELECTION: KEY's value in the script's output.
value() { bash ci/ci-job-select.sh "$2" | sed -n "s/^$1=//p"; }

expect() { # <label> <want> <got>
	if [ "$2" = "$3" ]; then
		echo "  ok   $1"
	else
		echo "  FAIL $1: expected '$2', got '$3'"
		failures=$((failures + 1))
	fi
}

expect "one scenario leg is the only leg" electron-3-of-7 \
	"$(value scenario-legs scenario-lanes:electron-3-of-7)"
expect "two scenario selections are both kept" electron-3-of-7,firefox \
	"$(value scenario-legs scenario-lanes:electron-3-of-7,scenario-lanes:firefox)"
expect "scenario-lanes named bare runs every leg" "" \
	"$(value scenario-legs scenario-lanes)"
expect "one TUI shard excludes the other seven" 1,2,4,5,6,7,8 \
	"$(value tui-exclude tui-tests:3 | jq -r 'map(.shard) | join(",")')"
expect "one GPUI shard excludes the other nineteen" 19 \
	"$(value gpui-exclude gpui-window-captures:7 | jq 'length')"
expect "a leg brings the job it needs" true \
	"$(value run scenario-lanes:firefox | jq '."ct-build"')"
expect "a job not selected does not run" false \
	"$(value run scenario-lanes:firefox | jq '."tui-tests"')"
rc=0
bash ci/ci-job-select.sh no-such-job >/dev/null 2>&1 || rc=$?
expect "an unknown job is refused" 2 "$rc"

if [ "$failures" -gt 0 ]; then
	echo "ci-job-select-test: ${failures} failure(s)"
	exit 1
fi
echo "ci-job-select-test: OK"
