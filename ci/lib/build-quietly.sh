#!/usr/bin/env bash
# build-quietly.sh NAME COMMAND [ARG...] -- run a build and report it in one
# line: its name, pass or fail, the exit status and how long it took.
#
#   ct-mcr: pass (exit 0, 312 s)
#
# Everything COMMAND prints goes to a file in a folder that only this user can
# read. In a workflow that is one folder for each run and job,
#   ~/.local/state/codetracer-build-output/<run>-<attempt>-<job>/
# outside $RUNNER_TEMP and the workspace, so no upload of either picks it up
# and it outlives the job; folders untouched for seven days are removed. Where
# that cannot be made, and outside a workflow, it is a new folder under
# $RUNNER_TEMP or $TMPDIR. Outside a workflow the file is named before COMMAND
# starts. The exit status is COMMAND's. ci/test/build-quietly-test.sh holds all
# of it.
set -uo pipefail

name="${1:?usage: build-quietly.sh NAME COMMAND [ARG...]}"
shift
[ "$#" -gt 0 ] || {
	echo "usage: build-quietly.sh NAME COMMAND [ARG...]" >&2
	exit 2
}

# kept_output: a new file in this run and job's folder; fails where there is
# no writable home.
kept_output() {
	umask 077 # in this substitution alone, not for COMMAND
	local root="${HOME:?}/.local/state/codetracer-build-output" dir
	dir="$root/${GITHUB_RUN_ID:-0}-${GITHUB_RUN_ATTEMPT:-0}-${GITHUB_JOB:-job}"
	mkdir -p "$dir" && chmod 700 "$root" "$dir" || return 1
	find "$root" -mindepth 1 -maxdepth 1 -type d -mtime +6 -exec rm -rf {} + || :
	mktemp "$dir/$(tr -c 'A-Za-z0-9\n' - <<<"$name").XXXXXX"
}
output=""
[ "${GITHUB_ACTIONS:-}" != true ] || output="$(kept_output 2>/dev/null)" || output=""
if [ -z "$output" ]; then
	output_dir="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/build-output.XXXXXX")" || exit 1
	output="$output_dir/output.log"
fi

[ "${GITHUB_ACTIONS:-}" = true ] || echo "$name: output in $output" >&2

started="$SECONDS"
rc=0
"$@" >"$output" 2>&1 || rc=$?
verdict=pass
[ "$rc" -eq 0 ] || verdict=fail
echo "$name: $verdict (exit $rc, $((SECONDS - started)) s)"
exit "$rc"
