#!/usr/bin/env bash
#
# owned-process-stops-test.sh — tests, tools and recipes end only the
# processes they started.
#
# THE RULE
# --------
# Code that has to end processes ends exactly the ones it started: a PID it
# holds, a process group it created, or the descendants of a process it holds.
# It never picks processes by name or by command line. `killall <name>` and
# `pkill -f <pattern>` also match every other process of the same user with
# that name or command line (another checkout's `replay-server`, another
# session's Electron app, an editor's or an agent's `node`), and `pkill -f` can
# match the shell that runs it. On a machine shared by several checkouts and
# sessions that is not hypothetical: `just stop` ran `killall -9 node`, and the
# recorder's stop ran `killall -SIGINT replay-server`.
#
# WHAT THIS SUITE HOLDS
# ---------------------
#   1. The detector reports every kill-by-name shape in
#      ci/test/owned-process-stops.fixture.txt and none of the owned forms or
#      prose there. A scan whose patterns have rotted reports a clean tree, so
#      the detector is checked before its answer about the tree is believed.
#   2. No tracked source file under src/, tools/, scripts/ or ci/, and no
#      recipe in the justfile, ends processes by name or pattern: no
#      `killall`, no `pkill` other than `pkill -P <pid>` (the children of a
#      PID the caller holds), and no `pgrep` result handed to `kill` on the
#      same line.
#   3. The capture library's stops (scripts/docs/deep-review-capture-lib.sh)
#      end the process group they are given, including members whose leader
#      has exited, escalate to SIGKILL, and spare a decoy running the same
#      command line; they refuse group 1 and below and the caller's own group.
#
# The Nim primitives (src/common/owned_processes.nim) and `ct`'s dispatcher
# stop (src/ct/launch/cleanup.nim) are held by the suites beside them.
#
# WHAT IT DOES NOT COVER, so a pass is not read as more than it is: the scan
# is textual. It skips whole-line comments and `/* … */` spans, because this
# suite, the fixture and the code it guards describe the defect in prose; it
# cannot tell a live command inside a here-doc from text; and a `pgrep` whose
# output reaches `kill` on a later line is not seen.
#
# Part 3 reads the process table from /proc, as the library does on Linux,
# and needs no `ps` (the lint shell has none).
#
# Run:  bash ci/test/owned-process-stops-test.sh
# Exit: 0 every contract holds, 1 a contract failed, 2 could not run.

set -uo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.." || exit 2

FIXTURE_FILE="ci/test/owned-process-stops.fixture.txt"
EXPECTED_ASSERTIONS=16

# Text that ends processes chosen by name or command line. `kil[l]all`,
# `pki[l]l` and `pgre[p]` match the command names while their own spelling
# here does not, so this file is not a violation of itself.
NAME_KILL='(^|[^[:alnum:]_.-])(kil[l]all|pki[l]l)([^[:alnum:]_-]|$)'
PGREP_KILL='pgre[p][^[:alnum:]_-].*(^|[^[:alnum:]_-])kill([^[:alnum:]_-]|$)|(^|[^[:alnum:]_-])kill[^[:alnum:]_-].*pgre[p]([^[:alnum:]_-]|$)'
# …unless it selects the children of a PID the caller holds.
PARENT_SELECT='(^|[^[:alnum:]_-])(-P|--parent)([^[:alnum:]_-]|$)'
# Whole-line comments in the languages scanned.
COMMENT_LINE='^[[:space:]]*(#|//|/\*|\*([[:space:]]|$))'
# The source files scanned: scripts, tests and tools in every language this
# tree uses to start and stop processes, and the recipe files.
SOURCE_FILES='\.(sh|bash|zsh|nim|nims|py|js|mjs|cjs|ts|tsx|rs|go|rb|pl|just|mk)$|(^|/)(justfile|Justfile|Makefile)$'

executed=0
failed=0
ok() {
	executed=$((executed + 1))
	echo "  ok   $*"
}
bad() {
	executed=$((executed + 1))
	failed=$((failed + 1))
	echo "  FAIL $*"
}

# filter_hits — reads `grep -nH` lines and prints `<file>:<line><TAB><text>`
# for each one that is a violation.
filter_hits() {
	local hit file rest line text
	while IFS= read -r hit; do
		file="${hit%%:*}"
		rest="${hit#*:}"
		line="${rest%%:*}"
		text="${rest#*:}"
		[[ ${text} =~ ${COMMENT_LINE} ]] && continue
		# Drop `/* … */` spans: a trailing comment on a code line is prose.
		text="${text//\/\**\*\//}"
		[[ ${text} =~ ${NAME_KILL} || ${text} =~ ${PGREP_KILL} ]] || continue
		[[ ${text} =~ ${PARENT_SELECT} ]] && continue
		printf '%s:%s\t%s\n' "${file}" "${line}" "${text}"
	done
}

# detect — the NUL-separated file names on stdin, scanned.
detect() {
	{ xargs -0 grep -nHE -- "${NAME_KILL}|${PGREP_KILL}" 2>/dev/null || true; } |
		filter_hits
}

WORK="$(mktemp -d)" || exit 2
STARTED_GROUPS=()
STARTED_PIDS=()
cleanup() {
	# Only what this suite started: the groups it created and the PIDs it
	# holds, by number.
	local pgid pid
	for pgid in "${STARTED_GROUPS[@]}"; do
		kill -s KILL -- "-${pgid}" 2>/dev/null || true
	done
	for pid in "${STARTED_PIDS[@]}"; do
		kill -s KILL "${pid}" 2>/dev/null || true
	done
	rm -rf "${WORK}"
}
trap cleanup EXIT

echo "=== code ends only the processes it started ==="
echo

# ---------------------------------------------------------------------------
echo "1. the detector reports every kill-by-name shape and none of the owned forms"

if [[ ! -f ${FIXTURE_FILE} ]]; then
	bad "${FIXTURE_FILE} is missing, so the detector cannot be checked"
	echo "owned-process-stops-test: cannot trust the scan; stopping."
	exit 1
fi
cases="$(grep -E $'^(HIT|MISS)\t' "${FIXTURE_FILE}" || true)"
cut -f2- <<<"${cases}" >"${WORK}/cases.txt"
reported="$(printf '%s\0' "${WORK}/cases.txt" | detect | cut -f1 | sed 's/.*://')"
missed=0
flagged=0
hits=0
misses=0
n=0
while IFS= read -r row; do
	n=$((n + 1))
	[[ -n ${row} ]] || continue
	verdict="${row%%$'\t'*}"
	if grep -qx "${n}" <<<"${reported}"; then fired=1; else fired=0; fi
	if [[ ${verdict} == HIT ]]; then
		hits=$((hits + 1))
		if ((fired == 0)); then
			missed=$((missed + 1))
			echo "       missed: ${row#*$'\t'}"
		fi
	else
		misses=$((misses + 1))
		if ((fired == 1)); then
			flagged=$((flagged + 1))
			echo "       flagged: ${row#*$'\t'}"
		fi
	fi
done <<<"${cases}"
if ((hits >= 10 && misses >= 10)); then
	ok "the fixture carries ${hits} kill-by-name cases and ${misses} owned or prose cases"
else
	bad "the fixture carries only ${hits} HIT and ${misses} MISS cases; it is meant to carry every shape"
fi
if ((missed == 0)); then
	ok "the detector reports all ${hits} kill-by-name cases"
else
	bad "the detector missed ${missed} kill-by-name case(s)"
fi
if ((flagged == 0)); then
	ok "the detector reports none of the ${misses} owned or prose cases"
else
	bad "the detector reported ${flagged} owned or prose case(s)"
fi
if ((missed > 0 || flagged > 0)); then
	echo "owned-process-stops-test: the detector does not work, so its scan of the tree would mean nothing; stopping."
	exit 1
fi
echo

# ---------------------------------------------------------------------------
echo "2. no source file or recipe ends processes by name or pattern"

git ls-files -z -- src tools scripts ci justfile >"${WORK}/tracked" || exit 2
grep -zE "${SOURCE_FILES}" "${WORK}/tracked" >"${WORK}/sources" || true
scanned="$(tr -cd '\0' <"${WORK}/sources" | wc -c)"
if ((scanned >= 100)); then
	ok "the scan covers ${scanned} source files"
else
	bad "the scan covers only ${scanned} source files; the file list is broken"
fi
violations="$(detect <"${WORK}/sources")"
if [[ -z ${violations} ]]; then
	ok "no killall, no pkill other than pkill -P <pid>, no pgrep handed to kill"
else
	bad "processes are ended by name or pattern; end the PIDs or the process group you started instead:"
	while IFS= read -r violation; do
		echo "         ${violation}"
	done <<<"${violations}"
fi
echo

# ---------------------------------------------------------------------------
echo "3. the capture library ends the group it is given, and nothing else"

if [[ ! -d /proc/self ]]; then
	bad "no /proc here: part 3 reads the process table from it"
	echo "owned-process-stops-test summary: expected=${EXPECTED_ASSERTIONS} executed=${executed} failed=${failed}"
	exit 1
fi
# shellcheck source=scripts/docs/deep-review-capture-lib.sh
source scripts/docs/deep-review-capture-lib.sh
CTDR_LABEL="owned-process-stops-test"
# A missing helper would make the checks below fail open (`command not found`
# is not "still running"), so their presence is checked first.
for helper in ctdr_process_group ctdr_process_running ctdr_group_running \
	ctdr_stop_group ctdr_stop_recorded_groups; do
	if ! declare -F "${helper}" >/dev/null; then
		bad "scripts/docs/deep-review-capture-lib.sh defines no ${helper}"
		echo "owned-process-stops-test summary: expected=${EXPECTED_ASSERTIONS} executed=${executed} failed=${failed}"
		exit 1
	fi
done

# children_of <pid> — the PIDs whose parent is <pid>, from /proc.
children_of() {
	local stat line ppid
	for stat in /proc/[0-9]*/stat; do
		read -r line 2>/dev/null <"${stat}" || continue
		read -r _ ppid _ <<<"${line##*\) }"
		if [[ ${ppid} == "$1" ]]; then
			line="${stat#/proc/}"
			echo "${line%/stat}"
		fi
	done
}

# settle <count> <pid> — the children of <pid> once it has <count> of them
# (or what it has after five seconds; the caller's count check then fails).
settle() {
	local count="$1" pid="$2" tries=0 found
	while :; do
		found="$(children_of "${pid}")"
		if (($(grep -c . <<<"${found}") >= count)) || ((tries >= 50)); then
			[[ -z ${found} ]] || echo "${found}"
			return
		fi
		sleep 0.1
		tries=$((tries + 1))
	done
}

# none_running / all_running <pid>... — by /proc state; a zombie has exited.
none_running() {
	local pid
	for pid in "$@"; do
		ctdr_process_running "${pid}" && return 1
	done
	return 0
}
all_running() {
	local pid
	for pid in "$@"; do
		ctdr_process_running "${pid}" || return 1
	done
	return 0
}

script='sleep 600 & sleep 600 & wait'

# The group: a job under `set -m` leads a process group of its own, as `ct`
# does in capture-deep-review-screenshots.sh. The decoy runs the same command
# line in this suite's own group, where `pkill -f` would have found it too.
set -m
bash -c "${script}" </dev/null &
group=$!
disown "${group}" # its end is checked here, not reported by bash
set +m
STARTED_GROUPS+=("${group}")
bash -c "${script}" </dev/null &
decoy=$!
disown "${decoy}"
STARTED_PIDS+=("${decoy}")
mapfile -t members < <(settle 2 "${group}")
mapfile -t decoys < <(settle 2 "${decoy}")
STARTED_PIDS+=("${decoys[@]}")
if [[ "$(ctdr_process_group "${group}")" == "${group}" && ${#members[@]} -eq 2 && ${#decoys[@]} -eq 2 ]]; then
	ok "a job started under set -m leads its own group, with its two children in it"
else
	bad "the group under test did not form (group $(ctdr_process_group "${group}"), ${#members[@]} and ${#decoys[@]} children)"
fi

if ctdr_stop_group 1 2>/dev/null || ctdr_stop_group 0 2>/dev/null; then
	bad "ctdr_stop_group accepted group 1 or 0"
else
	ok "ctdr_stop_group refuses group 1 and group 0"
fi
own="$(ctdr_process_group "$$")"
if ctdr_stop_group "${own}" 2>/dev/null; then
	bad "ctdr_stop_group accepted this suite's own group ${own}"
else
	ok "ctdr_stop_group refuses the caller's own group"
fi

if ctdr_stop_group "${group}" 3; then
	ok "ctdr_stop_group reports the group stopped"
else
	bad "ctdr_stop_group reports that group ${group} is still running"
fi
if none_running "${group}" "${members[@]}"; then
	ok "every process of the group has exited"
else
	bad "a process of group ${group} is still running"
fi
if all_running "${decoy}" "${decoys[@]}"; then
	ok "the decoy with the same command line, outside the group, still runs"
else
	bad "the decoy outside the group was stopped too"
fi

# A group whose members ignore SIGTERM (`trap '' TERM` is inherited).
set -m
bash -c "trap '' TERM; ${script}" </dev/null &
stubborn=$!
disown "${stubborn}"
set +m
STARTED_GROUPS+=("${stubborn}")
mapfile -t stubborn_members < <(settle 2 "${stubborn}")
if ((${#stubborn_members[@]} == 2)) && ctdr_stop_group "${stubborn}" 1 &&
	none_running "${stubborn}" "${stubborn_members[@]}"; then
	ok "a group that ignores SIGTERM is killed once the grace period is over"
else
	bad "group ${stubborn}, which ignores SIGTERM, is still running"
fi

# The recorded groups, as the views driver records each app it launches.
mkdir -p "${WORK}/apps"
# An app whose main process has exited and left a helper behind in its group.
# The leader names its helper before it exits, which is how the helper is
# found once it is no longer anybody's child here.
set -m
bash -c 'sleep 600 & echo "$!" >"$0"; exit 0' "${WORK}/helper.pid" </dev/null &
orphaned=$!
disown "${orphaned}"
set +m
STARTED_GROUPS+=("${orphaned}")
orphans=()
for _ in $(seq 50); do
	if ! ctdr_process_running "${orphaned}" && [[ -s ${WORK}/helper.pid ]]; then
		orphans=("$(<"${WORK}/helper.pid")")
		break
	fi
	sleep 0.1
done
STARTED_PIDS+=("${orphans[@]}")
# An app still running.
set -m
bash -c "${script}" </dev/null &
app=$!
disown "${app}"
set +m
STARTED_GROUPS+=("${app}")
mapfile -t app_members < <(settle 2 "${app}")
printf '%s\n' "${orphaned}" >"${WORK}/apps/app-${orphaned}.pid"
printf '%s\n' "${app}" >"${WORK}/apps/app-${app}.pid"
# A recorded PID that leads no group (the decoy, in this suite's group), and
# two files that name nobody.
printf '%s\n' "${decoy}" >"${WORK}/apps/app-${decoy}.pid"
printf '1\n' >"${WORK}/apps/app-one.pid"
printf 'not a pid\n' >"${WORK}/apps/app-garbled.pid"
if ctdr_stop_recorded_groups "${WORK}/apps" 3 2>/dev/null; then
	ok "ctdr_stop_recorded_groups reports every recorded group stopped"
else
	bad "ctdr_stop_recorded_groups reports a recorded group still running"
fi
if none_running "${app}" "${app_members[@]}"; then
	ok "a recorded app's group, leader and helpers, has exited"
else
	bad "a process of the recorded group ${app} is still running"
fi
if [[ ${#orphans[@]} -eq 1 ]] && none_running "${orphans[@]}"; then
	ok "a helper left in a recorded group after its leader exited has been stopped"
else
	bad "the helper left in recorded group ${orphaned} is still running (${#orphans[@]} found)"
fi
if all_running "${decoy}" "${decoys[@]}"; then
	ok "a recorded PID that leads no group is not signalled, nor is its group"
else
	bad "the decoy, recorded but leading no group, was stopped"
fi
echo

echo "owned-process-stops-test summary: expected=${EXPECTED_ASSERTIONS} executed=${executed} failed=${failed}"
if ((executed != EXPECTED_ASSERTIONS)); then
	echo "owned-process-stops-test: ran ${executed} contract(s), expected ${EXPECTED_ASSERTIONS}."
	exit 1
fi
if ((failed > 0)); then
	echo "owned-process-stops-test: ${failed} contract(s) failed."
	exit 1
fi
echo "owned-process-stops-test: all contracts hold."
