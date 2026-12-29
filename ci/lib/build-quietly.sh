#!/usr/bin/env bash
# build-quietly.sh NAME COMMAND [ARG...] -- run a build and report it in one
# line: its name, pass or fail, the exit status and how long it took.
#
#   ct-mcr: pass (exit 0, 312 s)
#
# Everything COMMAND prints goes to a file in a folder of its own that only
# this user can read, under $RUNNER_TEMP in a workflow and $TMPDIR elsewhere.
# Outside a workflow that file is named before COMMAND starts. The exit status is
# COMMAND's. ci/test/build-quietly-test.sh holds all of it.
set -uo pipefail

name="${1:?usage: build-quietly.sh NAME COMMAND [ARG...]}"
shift
[ "$#" -gt 0 ] || {
	echo "usage: build-quietly.sh NAME COMMAND [ARG...]" >&2
	exit 2
}

output_dir="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/build-output.XXXXXX")" || exit 1
chmod 700 "$output_dir"
output="$output_dir/output.log"

[ "${GITHUB_ACTIONS:-}" = true ] || echo "$name: output in $output" >&2

started="$SECONDS"
rc=0
"$@" >"$output" 2>&1 || rc=$?
verdict=pass
[ "$rc" -eq 0 ] || verdict=fail
echo "$name: $verdict (exit $rc, $((SECONDS - started)) s)"
exit "$rc"
