#!/usr/bin/env bash
# ci-job-select.sh -- which jobs (and which matrix legs) a filtered
# codetracer.yml dispatch runs.
#
# Usage: ci/ci-job-select.sh "<selection>" [workflow]   (writes key=value lines)
#
# THE SELECTION is a comma- or space-separated list of
#
#   <job>                      a top-level job of codetracer.yml, by its id
#   scenario-lanes:<run|leg>   one run's legs (electron, electron-monaco,
#                              firefox) or one leg (electron-3-of-7)
#   tui-tests:<shard>          one TUI shard, 1..8
#   gpui-window-captures:<shard>  one GPUI capture shard, 1..20
#
# Every named job runs with everything it `needs`, transitively. A job named
# only through a leg runs with just those legs; named bare, it runs whole.
# Empty: every job runs, as on a push (the workflow never asks this script
# then, but the answer is the same).
#
# OUTPUT (for $GITHUB_OUTPUT):
#   run=<JSON object job -> true|false>
#   scenario-legs=<comma list of run/leg names, "" = all>
#   tui-exclude=<JSON list of {shard: n} to exclude>
#   gpui-exclude=<JSON list of {shard: n} to exclude>
#
# A name that is not a job, or a leg form on another job, is refused (exit 2)
# naming it, so a typo cannot quietly select nothing.
set -euo pipefail

sel="${1:-}"
wf="${2:-.github/workflows/codetracer.yml}"

# `needs` is a scalar or a list; both become a list.
needs_json="$(yq -o=json -I0 '.jobs | map_values(.needs // [])' "$wf" |
	jq -c 'map_values(if type == "string" then [.] else . end)')"
all_jobs="$(jq -r 'keys[]' <<<"$needs_json")"

# A literal key of these two is always QUOTED: shfmt cannot tell an associative
# array from an indexed one, so it reads an unquoted `want[visual-replay-tools]`
# as arithmetic and rewrites it to `want[visual - replay - tools]`, which is
# another key (https://github.com/mvdan/sh#caveats).
declare -A want=() legs=()
bad=()
for tok in ${sel//,/ }; do
	job="${tok%%:*}"
	leg=""
	[[ $tok == *:* ]] && leg="${tok#*:}"
	if ! grep -qxF -- "$job" <<<"$all_jobs"; then
		bad+=("$tok (no job '$job')")
		continue
	fi
	if [[ -n $leg ]]; then
		case "$job" in
		scenario-lanes) [[ $leg =~ ^[a-z]+(-[a-z]+)*(-[0-9]+-of-[0-9]+)?$ ]] || {
			bad+=("$tok (not a run or leg name)")
			continue
		} ;;
		tui-tests) [[ $leg =~ ^[1-8]$ ]] || {
			bad+=("$tok (TUI shards are 1..8)")
			continue
		} ;;
		gpui-window-captures) [[ $leg =~ ^([1-9]|1[0-9]|20)$ ]] || {
			bad+=("$tok (GPUI shards are 1..20)")
			continue
		} ;;
		*)
			bad+=("$tok ($job has no legs to select)")
			continue
			;;
		esac
		# A bare name already selected the whole job; it wins over a leg.
		[[ ${legs[$job]:-} == ALL ]] || legs[$job]+="${legs[$job]:+,}$leg"
	else
		legs[$job]="ALL"
	fi
	want[$job]=1
done
# A job that waits for another's ARTIFACT rather than `needs` it: the legs of
# scenario-lanes, tui-tests and gpui-window-captures restore the run's
# visual-replay-tools artifact (ci/wait-for-run-artifact.sh), and would wait
# out their bound without it.
for j in scenario-lanes tui-tests gpui-window-captures; do
	[[ -n ${want[$j]:-} ]] && want["visual-replay-tools"]=1
done
if [[ ${#bad[@]} -gt 0 ]]; then
	printf 'ci-job-select: refused: %s\n' "${bad[@]}" >&2
	exit 2
fi

# The closure over `needs`.
selected="$(printf '%s\n' "${!want[@]}")"
if [[ -z $sel ]]; then
	selected="$all_jobs"
fi
closure="$(jq -r --arg s "$selected" '
	. as $n
	| [$s | split("\n")[] | select(. != "")] as $start
	| def walk_needs($todo; $seen):
		if ($todo | length) == 0 then $seen
		else ($todo[0]) as $j
		| if ($seen | index($j)) then walk_needs($todo[1:]; $seen)
		  else walk_needs($todo[1:] + ($n[$j] // []); $seen + [$j]) end
		end;
	walk_needs($start; []) | .[]' <<<"$needs_json")"

run="$(jq -cn --arg all "$all_jobs" --arg c "$closure" '
	($c | split("\n") | map(select(. != ""))) as $on
	| [$all | split("\n")[] | select(. != "") | {key: ., value: (. as $j | $on | index($j) != null)}]
	| from_entries')"

exclude_of() { # <job> <count>: the shards NOT selected, as matrix excludes
	local job="$1" n="$2" keep="${legs[$1]:-ALL}"
	if [[ $keep == ALL || -z $sel ]]; then
		echo '[]'
		return
	fi
	jq -cn --arg keep "$keep" --argjson n "$n" '
		($keep | split(",") | map(tonumber)) as $k
		| [range(1; $n + 1) | select(. as $s | $k | index($s) | not) | {shard: .}]'
}

scen="${legs["scenario-lanes"]:-ALL}"
[[ $scen == ALL || -z $sel ]] && scen=""

echo "run=$run"
echo "scenario-legs=$scen"
echo "tui-exclude=$(exclude_of tui-tests 8)"
echo "gpui-exclude=$(exclude_of gpui-window-captures 20)"
