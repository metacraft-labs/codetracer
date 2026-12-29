#!/usr/bin/env bash
# ci/test/clear-build-folders-test.sh -- ci/lib/clear-build-folders.sh removes a
# job's three cargo target folders and nothing else, and a job that runs it
# does so right after its checkout (or after the memory sampler, which a shard
# job starts first) and again as its last step, whatever the job's result.
set -uo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo" || exit 2
failures=0
ok() { echo "  ok   $*"; }
fail() {
	echo "  FAIL $*"
	failures=$((failures + 1))
}
work="$(mktemp -d "${TMPDIR:-/tmp}/clear-build-folders.XXXXXX")"
trap 'rm -rf "$work"' EXIT

plant() { # plant <workspace>: a checkout with builds, its clone, and neighbours
	mkdir -p "$1"/codetracer/{ci/lib,src/db-backend/{src,target/debug},src/backend-manager/target/release,target/logs}
	mkdir -p "$1"/codetracer-native-backend/{src,target/debug} "$1"/{codetracer-trace-format,elsewhere}/target/debug
	cp ci/lib/clear-build-folders.sh "$1/codetracer/ci/lib/"
}
clear_in() { GITHUB_ACTIONS="$2" bash "$1/codetracer/ci/lib/clear-build-folders.sh" >"$work/out" 2>&1; }
targets() { (cd "$1" && find . -name target | LC_ALL=C sort | tr '\n' ' '); }

echo "== what is removed"
plant "$work/a"
if clear_in "$work/a" true && [ "$(targets "$work/a")" = "./codetracer-trace-format/target ./codetracer/target ./elsewhere/target " ] &&
	[ -d "$work/a/codetracer/src/db-backend/src" ] && [ -d "$work/a/codetracer-native-backend/src" ]; then
	ok "the three target folders, and nothing beside them"
else
	fail "left: $(targets "$work/a"); $(cat "$work/out")"
fi
if clear_in "$work/a" true; then ok "with nothing to remove it succeeds"; else fail "nothing to remove: $(cat "$work/out")"; fi

plant "$work/b"
rm -rf "$work/b/codetracer-native-backend" "$work/b/codetracer/src/db-backend/target"
mkdir -p "$work/b/elsewhere/target"
ln -s "$work/b/elsewhere" "$work/b/codetracer-native-backend"
ln -s "$work/b/elsewhere/target" "$work/b/codetracer/src/db-backend/target"
if clear_in "$work/b" true && [ -d "$work/b/elsewhere/target/debug" ] && [ -L "$work/b/codetracer/src/db-backend/target" ]; then
	ok "nothing is removed through a link"
else
	fail "through a link: $(targets "$work/b"); $(cat "$work/out")"
fi

plant "$work/c"
if ! clear_in "$work/c" "" && [ -d "$work/c/codetracer/src/db-backend/target/debug" ]; then
	ok "outside CI it refuses and removes nothing"
else
	fail "ran outside CI: $(cat "$work/out")"
fi

echo "== the jobs that run it"
# One line per job: <file> <job> <the step it belongs in> <steps that run it> <steps> <the last step's if>
awk '
	function out() { if (runs != "") print file, job, first, runs, step, last; }
	FNR == 1 { out(); job = ""; runs = ""; file = FILENAME; sub(/.*\//, "", file); in_jobs = 0 }
	/^jobs:/ { in_jobs = 1; next }
	!in_jobs { next }
	/^  [A-Za-z0-9_-]+:[ \t]*$/ { out(); job = $1; sub(/:$/, "", job); step = 0; checkout = 0; first = 0; runs = ""; last = "-"; next }
	/^      - / { step++; last = "-" }
	/uses: actions\/checkout@/ && !checkout { checkout = step; first = step + 1 }
	/^      - name: Sample memory in the background$/ && step == first { first++ }
	/^        if: / { last = $0; sub(/^ *if: */, "", last); gsub(/ /, "", last) }
	/run: bash ci\/lib\/clear-build-folders\.sh$/ { runs = runs (runs == "" ? "" : ",") step }
	END { out() }
' .github/workflows/*.yml >"$work/jobs"
if [ "$(wc -l <"$work/jobs")" -ge 10 ]; then ok "$(wc -l <"$work/jobs" | tr -d ' ') jobs run it"; else fail "only $(wc -l <"$work/jobs") jobs found, the search is broken: $(cat "$work/jobs")"; fi
while read -r file job first runs steps last; do
	if [ "$runs" = "$first,$steps" ] && [ "$last" = "always()" ]; then
		ok "$file: $job"
	else
		fail "$file: $job clears in step(s) $runs of $steps, the last one with if: $last; want $first and $steps, that one with always()"
	fi
done <"$work/jobs"

if [ "$failures" -gt 0 ]; then
	echo "clear-build-folders-test: $failures check(s) failed"
	exit 1
fi
echo "clear-build-folders-test: all checks passed"
