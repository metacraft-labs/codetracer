# shellcheck shell=bash
# owned-processes.sh — stop the processes a script or recipe started, by the
# process IDs it holds, and nothing else. Source it for the functions, or run
# it to stop the processes it is given:
#
#   bash scripts/lib/owned-processes.sh [--grace SECONDS] [--pidfile FILE]... [PID]...
#
#   source scripts/lib/owned-processes.sh
#   some-app & ownedproc_record "${WORK}/owned.pids" "$!"
#   trap 'ownedproc_stop --pidfile "${WORK}/owned.pids"' EXIT
#
# WHY. `pkill -f <pattern>` and `killall <name>` do not stop "our" processes:
# they stop EVERY process on the host whose command line contains the pattern,
# or whose name is the name. On a shared machine that includes other users',
# other checkouts' and other sessions' processes. A `pkill -f` with a common
# word ends any program whose arguments happen to contain that word (an
# editor with a file of that name open, a tool given it as text), and
# `killall -9 node` ends every Node.js program on the machine. A script, test
# or recipe therefore stops only what it started, which it knows by the PIDs
# it was handed when it started them.
#
# WHAT ONE PID COVERS
#   * the process itself;
#   * its descendants, found by PARENT PID, read before anything is signalled:
#     a child whose parent exits is re-parented and can no longer be traced to
#     the program that started it;
#   * the members of the process group it LEADS, when it leads one that is not
#     the caller's own. A program started in its own process group
#     (`set -m; app & pid=$!; set +m`, or Playwright's detached launch) keeps
#     a grandchild that was re-parented after a double fork in that group, so
#     the group still names it.
#
# WHAT IS NEVER SIGNALLED
#   * PID 1 and anything that is not a positive process ID;
#   * this shell, the process that started it, and every process above that
#     (a mistyped PID must not end the terminal it was typed in);
#   * the caller's own process group, as a group;
#   * a process whose START TIME differs from the one recorded with its PID: a
#     PID is reused once its process has exited, and the new owner of the
#     number is somebody else's process. `ownedproc_record` writes the start
#     time next to the PID; a PID given without one is checked only for being
#     alive when the stop begins.
#
# HOW. TERM to every covered process, up to `--grace` seconds (default 5) for
# them to exit, then KILL to the ones still running and to anything they
# started in the meantime. Each signal is sent only after the process's start
# time has been checked again.
#
# THE START TIME. On Linux it is field 22 of /proc/<pid>/stat, the clock ticks
# after boot at which the process started (proc_pid_stat(5),
# https://man7.org/linux/man-pages/man5/proc_pid_stat.5.html); elsewhere it is
# `ps -o lstart=`. Any other program that records PIDs for this library writes
# the same value (tools/visual-review/capture-deepreview-views.mjs does).
#
# EXIT STATUS of `ownedproc_stop`: 0 when every covered process has exited (or
# was not running to begin with); 1 when one is still running after KILL; 2 for
# a usage error or a PID it refuses, after it has stopped the PIDs it accepted.
#
# Works with bash 3.2 (macOS's /bin/bash): PIDs index sparse arrays, and
# nothing needs associative arrays.

# ownedproc_identity <pid>
#
# Prints the start time of the running process <pid> (see THE START TIME
# above). Prints nothing and returns 1 when no such process is running; a
# zombie has exited, so it counts as not running.
ownedproc_identity() {
	local pid="$1" stat rest out state start
	local -a fields
	[[ ${pid} =~ ^[1-9][0-9]*$ ]] || return 1
	if [[ -r /proc/self/stat ]]; then
		{ read -r stat <"/proc/${pid}/stat"; } 2>/dev/null || return 1
		# The name (field 2) is in parentheses and may itself contain spaces
		# and parentheses, so the fields are counted from the LAST ") ".
		rest="${stat##*) }"
		read -r -a fields <<<"${rest}"
		[[ ${fields[0]:-Z} != [ZX] && -n ${fields[19]:-} ]] || return 1
		printf '%s\n' "${fields[19]}"
	else
		out="$(ps -o stat= -o lstart= -p "${pid}" 2>/dev/null)" || return 1
		read -r state start <<<"${out}"
		[[ -n ${start} && ${state} != Z* ]] || return 1
		printf '%s\n' "${start}"
	fi
}

# ownedproc_record <pidfile> <pid>
#
# Appends "<pid> <start time>" to <pidfile>, for `ownedproc_stop --pidfile`.
# A process that has already exited is not recorded: there is nothing of it
# left to stop, and its number may already belong to someone else.
ownedproc_record() {
	local file="$1" pid="$2" identity
	identity="$(ownedproc_identity "${pid}")" || return 0
	printf '%s %s\n' "${pid}" "${identity}" >>"${file}"
}

# ownedproc_stop [--grace SECONDS] [--pidfile FILE]... [PID]...
#
# Stops each PID and what it covers (see the header). A --pidfile holds one
# "<pid> [<start time>]" per line, as `ownedproc_record` writes it; a missing
# pidfile means nothing was started, so nothing is stopped. With neither a PID
# nor a pidfile it stops nothing, prints its usage and returns 2.
ownedproc_stop() {
	local grace=5 have_pidfile=0 status=0 pid identity i leader waited
	local -a targets=() expected=()
	# Filled by _ownedproc_snapshot and _ownedproc_cover, which run in this
	# function's dynamic scope; nothing leaks into the caller's shell.
	local -a _ownedproc_ppid=() _ownedproc_pgid=() _ownedproc_start=()
	local -a _ownedproc_children=() _ownedproc_protected=() _ownedproc_cover_set=()
	local -a leaders=()

	while [[ $# -gt 0 ]]; do
		case "$1" in
		--grace)
			if [[ ! ${2:-} =~ ^[0-9]+$ ]]; then
				_ownedproc_say "--grace takes a whole number of seconds, not '${2:-}'"
				return 2
			fi
			grace=$((10#$2))
			shift 2
			;;
		--pidfile)
			if [[ -z ${2:-} ]]; then
				_ownedproc_say "--pidfile takes a file name"
				return 2
			fi
			have_pidfile=1
			if [[ -f $2 ]]; then
				while read -r pid identity || [[ -n ${pid} ]]; do
					[[ -z ${pid} || ${pid} == \#* ]] && continue
					targets+=("${pid}")
					expected+=("${identity}")
				done <"$2"
			fi
			shift 2
			;;
		-h | --help)
			_ownedproc_usage
			return 0
			;;
		--)
			shift
			while [[ $# -gt 0 ]]; do
				targets+=("$1")
				expected+=("")
				shift
			done
			;;
		-*)
			_ownedproc_say "unknown option '$1'"
			_ownedproc_usage >&2
			return 2
			;;
		*)
			targets+=("$1")
			expected+=("")
			shift
			;;
		esac
	done

	if [[ ${#targets[@]} -eq 0 ]]; then
		[[ ${have_pidfile} -eq 1 ]] && return 0
		_ownedproc_usage >&2
		return 2
	fi

	_ownedproc_snapshot
	_ownedproc_protect_callers

	for i in "${!targets[@]}"; do
		pid="${targets[i]}"
		if [[ ! ${pid} =~ ^[0-9]+$ ]] || [[ $((10#${pid})) -le 1 ]]; then
			_ownedproc_say "refusing '${pid}': not the ID of a process this run started"
			status=2
			continue
		fi
		pid=$((10#${pid}))
		if [[ -n ${_ownedproc_protected[pid]:-} ]]; then
			_ownedproc_say "refusing pid ${pid}: it is this shell or one of the processes that started it"
			status=2
			continue
		fi
		identity="${_ownedproc_start[pid]:-}"
		if [[ -z ${identity} ]]; then
			_ownedproc_say "pid ${pid} is not running; nothing to stop for it"
			continue
		fi
		if [[ -n ${expected[i]} && ${expected[i]} != "${identity}" ]]; then
			_ownedproc_say "pid ${pid} has exited; its number now belongs to another process, which is left alone"
			continue
		fi
		leaders+=("${pid}")
	done

	[[ ${#leaders[@]} -eq 0 ]] && return "${status}"

	_ownedproc_cover "${leaders[@]}"
	for leader in "${leaders[@]}"; do
		_ownedproc_say "stopping pid ${leader} ($(_ownedproc_name "${leader}")) and what it started"
	done

	_ownedproc_signal TERM
	waited=0
	while _ownedproc_any_running && [[ ${waited} -lt $((grace * 5)) ]]; do
		sleep 0.2
		waited=$((waited + 1))
	done

	if _ownedproc_any_running; then
		# Whatever the survivors started since the first look is theirs, and
		# so the caller's, too: look again, from every process in the set.
		_ownedproc_snapshot
		_ownedproc_cover "${leaders[@]}" "${!_ownedproc_cover_set[@]}"
		_ownedproc_signal KILL
		waited=0
		while _ownedproc_any_running && [[ ${waited} -lt 10 ]]; do
			sleep 0.2
			waited=$((waited + 1))
		done
		for pid in "${!_ownedproc_cover_set[@]}"; do
			if _ownedproc_is_running "${pid}"; then
				_ownedproc_say "pid ${pid} ($(_ownedproc_name "${pid}")) is still running after KILL"
				status=1
			fi
		done
	fi
	return "${status}"
}

_ownedproc_say() {
	printf 'owned-processes: %s\n' "$*" >&2
}

_ownedproc_usage() {
	cat <<'USAGE'
usage: owned-processes.sh [--grace SECONDS] [--pidfile FILE]... [PID]...

Stops each PID, the processes it started (found by parent PID) and the members
of the process group it leads: TERM, up to SECONDS (default 5) to exit, then
KILL. It never selects a process by its name or command line, so name the
processes to stop by their PID. A CodeTracer window's PID is the number in its
run directory, `run-<pid>` under `just findtmp`.
USAGE
}

# _ownedproc_name <pid> — the process's name, for messages only.
_ownedproc_name() {
	local name=""
	if [[ -r /proc/$1/comm ]]; then
		{ read -r name <"/proc/$1/comm"; } 2>/dev/null || name=""
	else
		name="$(ps -o comm= -p "$1" 2>/dev/null)" || name=""
		name="${name##*/}"
	fi
	printf '%s\n' "${name:-exited}"
}

# _ownedproc_snapshot — reads every running process's parent, process group
# and start time into the caller's _ownedproc_ppid / _ownedproc_pgid /
# _ownedproc_start (indexed by PID), and its children into
# _ownedproc_children. One consistent look, so that the tree is walked as it
# was before anything in it was signalled.
_ownedproc_snapshot() {
	local f pid ppid pgid state start stat rest
	local -a fields
	_ownedproc_ppid=()
	_ownedproc_pgid=()
	_ownedproc_start=()
	_ownedproc_children=()
	if [[ -r /proc/self/stat ]]; then
		for f in /proc/[0-9]*/stat; do
			{ read -r stat <"${f}"; } 2>/dev/null || continue
			pid="${f#/proc/}"
			pid="${pid%/stat}"
			rest="${stat##*) }"
			read -r -a fields <<<"${rest}"
			# fields[0] is the state (field 3), [1] the parent (4), [2] the
			# process group (5), [19] the start time (22).
			[[ ${fields[0]:-Z} != [ZX] && -n ${fields[19]:-} ]] || continue
			_ownedproc_ppid[pid]="${fields[1]}"
			_ownedproc_pgid[pid]="${fields[2]}"
			_ownedproc_start[pid]="${fields[19]}"
		done
	else
		while read -r pid ppid pgid state start; do
			[[ ${pid} =~ ^[0-9]+$ && ${state} != Z* && -n ${start} ]] || continue
			_ownedproc_ppid[pid]="${ppid}"
			_ownedproc_pgid[pid]="${pgid}"
			_ownedproc_start[pid]="${start}"
		done < <(ps -A -o pid= -o ppid= -o pgid= -o stat= -o lstart= 2>/dev/null)
	fi
	for pid in "${!_ownedproc_ppid[@]}"; do
		ppid="${_ownedproc_ppid[pid]}"
		_ownedproc_children[ppid]="${_ownedproc_children[ppid]:-} ${pid}"
	done
}

# _ownedproc_protect_callers — marks this shell and every process above it in
# _ownedproc_protected, so that neither a PID nor a tree walk can reach them.
_ownedproc_protect_callers() {
	local pid=$$ hops=0
	_ownedproc_protected=()
	while [[ -n ${pid} && ${pid} -gt 1 && ${hops} -lt 4096 ]]; do
		_ownedproc_protected[pid]=1
		pid="${_ownedproc_ppid[pid]:-}"
		hops=$((hops + 1))
	done
	[[ ${PPID:-0} -gt 1 ]] && _ownedproc_protected[PPID]=1
	return 0
}

# _ownedproc_cover <pid>... — adds the PIDs, their descendants and the members
# of the process groups they lead (other than this shell's own group) to
# _ownedproc_cover_set, mapping each to the start time it had in the snapshot.
# A process already in the set keeps the start time it was first seen with,
# and one whose number now belongs to a process with another start time is
# neither added again nor walked: the new owner is not ours, nor are its
# children or its group.
_ownedproc_cover() {
	local own_group="${_ownedproc_pgid[$$]:-}" pid child member
	local -a queue=("$@")
	local -a groups=()
	for pid in "$@"; do
		[[ -n ${_ownedproc_start[pid]:-} ]] || continue
		if [[ -n ${_ownedproc_cover_set[pid]:-} &&
			${_ownedproc_cover_set[pid]} != "${_ownedproc_start[pid]}" ]]; then
			continue
		fi
		if [[ ${_ownedproc_pgid[pid]:-} == "${pid}" && ${pid} != "${own_group}" ]]; then
			groups+=("${pid}")
		fi
	done
	if [[ ${#groups[@]} -gt 0 ]]; then
		for member in "${!_ownedproc_pgid[@]}"; do
			for pid in "${groups[@]}"; do
				[[ ${_ownedproc_pgid[member]} == "${pid}" ]] && queue+=("${member}")
			done
		done
	fi
	while [[ ${#queue[@]} -gt 0 ]]; do
		pid="${queue[0]}"
		queue=("${queue[@]:1}")
		[[ -n ${_ownedproc_protected[pid]:-} || -z ${_ownedproc_start[pid]:-} ]] && continue
		if [[ -z ${_ownedproc_cover_set[pid]:-} ]]; then
			_ownedproc_cover_set[pid]="${_ownedproc_start[pid]}"
		elif [[ ${_ownedproc_cover_set[pid]} != "${_ownedproc_start[pid]}" ]]; then
			continue
		fi
		for child in ${_ownedproc_children[pid]:-}; do
			[[ -z ${_ownedproc_cover_set[child]:-} ]] && queue+=("${child}")
		done
	done
	return 0
}

# _ownedproc_is_running <pid> — the process in the set is still the one that
# was seen: running, with the same start time.
_ownedproc_is_running() {
	local now
	now="$(ownedproc_identity "$1")" || return 1
	[[ ${now} == "${_ownedproc_cover_set[$1]:-}" ]]
}

_ownedproc_any_running() {
	local pid
	for pid in "${!_ownedproc_cover_set[@]}"; do
		_ownedproc_is_running "${pid}" && return 0
	done
	return 1
}

# _ownedproc_signal <TERM|KILL> — sends the signal to every process in the set
# that is still the process it was when it was added.
_ownedproc_signal() {
	local pid
	for pid in "${!_ownedproc_cover_set[@]}"; do
		_ownedproc_is_running "${pid}" || continue
		kill -s "$1" "${pid}" 2>/dev/null || true
	done
	return 0
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
	set -uo pipefail
	ownedproc_stop "$@"
	exit $?
fi
