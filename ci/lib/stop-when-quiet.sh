#!/usr/bin/env bash
# stop-when-quiet.sh MINUTES COMMAND [ARG...] -- run COMMAND and end it when it
# has printed nothing for MINUTES, after showing where it stands.
#
# A job that hangs is otherwise ended by its time limit and leaves no trace of
# what it waited for. Before the end this prints COMMAND's own process tree and,
# on macOS, a short stack sample of the build tools in it. Processes appear by
# name only, and a program that isn't on the list below is not sampled, so no
# argument, environment or function name of one reaches the log.
#
# The exit status is COMMAND's, or 124 when it was ended here.
# ci/test/stop-when-quiet-test.sh holds this.
set -uo pipefail

minutes="${1:-}"
case "$minutes" in '' | *[!0-9]* | 0*) minutes="" ;; esac
[ -n "$minutes" ] && [ "$#" -ge 2 ] || {
	echo "usage: stop-when-quiet.sh MINUTES COMMAND [ARG...]" >&2
	exit 2
}
shift
# Seconds between two looks, and the length of a minute: the test shortens both.
look="${CT_QUIET_LOOK_SECONDS:-15}"
limit=$((minutes * ${CT_QUIET_MINUTE_SECONDS:-60}))

work="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/stop-when-quiet.XXXXXX")" || exit 1
trap 'rm -rf "$work"' EXIT
mkfifo "$work/pipe" || exit 1
: >"$work/output"

# descendants PID: PID and everything below it, one "pid depth name" a line.
descendants() {
	ps -A -o pid=,ppid=,ucomm= | awk -v root="$1" '
		{ pid = $1; parent[pid] = $2; $1 = $2 = ""; sub(/^ +/, ""); name[pid] = $0; kids[parent[pid]] = kids[parent[pid]] " " pid }
		function walk(p, d, list, n, i) {
			print p, d, name[p]
			n = split(kids[p], list, " ")
			for (i = 1; i <= n; i++) walk(list[i], d + 1)
		}
		END { if (root in name) walk(root, 0) }'
}

show_where_it_stands() {
	local pid depth name
	echo "stop-when-quiet: no output for $minutes minute(s); the processes of this command:"
	while read -r pid depth name; do
		printf '  %*s%s (%s)\n' "$((depth * 2))" "" "$name" "$pid"
	done <"$work/tree"
	command -v sample >/dev/null 2>&1 || return 0
	while read -r pid depth name; do
		case "$name" in
		repro | reprobuild | .repro-wrapped | .reprobuild-wra* | nix | nix-* | cargo | rustc | nim | just | direnv | git | ssh) ;;
		*) continue ;;
		esac
		echo "---- sample of $name ($pid) ----"
		sample "$pid" 5 -file "$work/sample" >/dev/null 2>&1 || {
			echo "(it could not be sampled)"
			continue
		}
		# The call graph alone: the head names paths, the end every library.
		sed -n '/^Call graph:/,/^Total number in stack/p' "$work/sample" | cut -c1-200 | head -n 80
	done <"$work/tree"
}

tee "$work/output" <"$work/pipe" &
printer=$!
"$@" >"$work/pipe" 2>&1 &
command_pid=$!

size=0
quiet_since=$SECONDS
stopped=0
while kill -0 "$command_pid" 2>/dev/null; do
	sleep "$look"
	now="$(wc -c <"$work/output")"
	if [ "$now" -ne "$size" ]; then
		size="$now"
		quiet_since=$SECONDS
	elif [ $((SECONDS - quiet_since)) -ge "$limit" ] && kill -0 "$command_pid" 2>/dev/null; then
		descendants "$command_pid" >"$work/tree"
		show_where_it_stands >&2
		stopped=1
		while read -r pid _; do kill "$pid" 2>/dev/null || :; done <"$work/tree"
		break
	fi
done
if [ "$stopped" = 1 ]; then
	echo "stop-when-quiet: ended the command" >&2
	sleep 1
	kill "$printer" 2>/dev/null || :
	exit 124
fi
rc=0
wait "$command_pid" || rc=$?
# A process that outlives the command can hold the pipe open: don't wait for it.
for _ in 1 2 3 4 5; do
	kill -0 "$printer" 2>/dev/null || break
	sleep 1
done
kill "$printer" 2>/dev/null || :
exit "$rc"
