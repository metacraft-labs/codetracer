#!/usr/bin/env bash
# ci/test/realise-within-memory-test.sh -- ci/realise-within-memory.sh builds
# one package at a time in a small container, and never repeats an attempt that
# the memory limit ended with the same settings.
#
# The script runs for real against a made-up cgroup directory and a command
# that records the Nix settings it was given.
set -euo pipefail
cd "$(dirname "$0")/../.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0
same() { # same WHAT ACTUAL EXPECTED
	if [ "$2" = "$3" ]; then echo "  ok   $1"; else
		printf '  FAIL %s\n    got      %s\n    expected %s\n' "$1" "$2" "$3"
		failures=$((failures + 1))
	fi
}

# `kill` fails and counts a memory kill, `fail` only fails, `ok` succeeds.
cat >"$work/command" <<'C'
#!/usr/bin/env bash
settings="${NIX_CONFIG:-none}"
echo "${settings//$'\n'/;}" >>"$WORK/settings"
read -r verdict rest <"$WORK/plan"
echo "$rest" >"$WORK/plan"
case "$verdict" in
kill)
	read -r _ count <"$WORK/cgroup/memory.events"
	echo "oom_kill $((count + 1))" >"$WORK/cgroup/memory.events"
	exit 1
	;;
fail) exit 1 ;;
esac
C
chmod +x "$work/command"

run() { # run LIMIT PLAN: sets $rc and $given, the settings of each attempt
	mkdir -p "$work/cgroup"
	rm -f "$work/cgroup/memory.max" "$work/cgroup/memory.events" "$work/settings"
	if [ "$1" != no-cgroup ]; then
		echo "$1" >"$work/cgroup/memory.max"
		echo "oom_kill 7" >"$work/cgroup/memory.events"
	fi
	echo "$2" >"$work/plan"
	rc=0
	WORK="$work" CT_CGROUP_DIR="$work/cgroup" CT_RETRY_PAUSE=0 NIX_CONFIG="keep = me" \
		bash ci/realise-within-memory.sh "$work/command" >"$work/log" 2>&1 || rc=$?
	given="$(tr '\n' '|' <"$work/settings")"
}
gib=$((1024 * 1024 * 1024))
own="keep = me"
four="keep = me;max-jobs = 1;cores = 4"
two="keep = me;max-jobs = 1;cores = 2"

run $((12 * gib)) "ok"
same "12 GiB: one package at a time" "$rc $given" "0 $four|"
same "12 GiB: the log says so" "$(grep -c 'has 12288 MiB of memory' "$work/log")" 1
run $((16 * gib)) "ok"
same "16 GiB: Nix's own settings" "$rc $given" "0 $own|"
run max "ok"
same "no limit: Nix's own settings" "$rc $given" "0 $own|"
run no-cgroup "fail ok"
same "no cgroup files: retried as it was" "$rc $given" "0 $own|$own|"
run max "fail fail fail ok"
same "an ordinary failure: three attempts, then red" "$rc $given" "1 $own|$own|$own|"
run $((20 * gib)) "kill ok"
same "a memory kill: the next attempt builds less" "$rc $given" "0 $own|$four|"
run $((12 * gib)) "kill ok"
same "a memory kill at four cores: two" "$rc $given" "0 $four|$two|"
run $((12 * gib)) "kill kill ok"
same "a memory kill at the smallest: no third attempt" "$rc $given" "1 $four|$two|"
same "and the log names the memory" "$(grep -c '::error::.*needs more memory' "$work/log")" 1

# A job without NIX_CONFIG: the settings must reach the command all the same.
echo $((12 * gib)) >"$work/cgroup/memory.max"
echo ok >"$work/plan"
rm "$work/settings"
env -u NIX_CONFIG WORK="$work" CT_CGROUP_DIR="$work/cgroup" \
	bash ci/realise-within-memory.sh "$work/command" >"$work/log" 2>&1
same "no NIX_CONFIG given: the settings are exported" "$(<"$work/settings")" ";max-jobs = 1;cores = 4"

# The step that builds a job's dev shells goes through the script.
action=.github/actions/provision-repro-lock-siblings/action.yml
# shellcheck disable=SC2016 # the text of the action, not this shell's variables
same "the provisioning action builds both dev shells with it" \
	"$(grep -c 'bash "$realise" nix develop' "$action")" 2
# shellcheck disable=SC2016
same "and names it" "$(grep -c 'realise="${CT_PROVISION_DIR}/ci/realise-within-memory.sh"' "$action")" 1

# The jobs that build their dev shell without that action.
same "beam-flow.yml builds its dev shell with it" \
	"$(grep -c 'bash ci/realise-within-memory.sh nix develop' .github/workflows/beam-flow.yml)" 1
same "cross-repo-tests.yml builds its dev shells with it" \
	"$(grep -c 'bash ci/realise-within-memory.sh nix develop' .github/workflows/cross-repo-tests.yml)" 2
same "codetracer.yml's jobs that build a dev shell themselves do so with it" \
	"$(grep -c 'run: bash ci/realise-within-memory.sh nix develop' .github/workflows/codetracer.yml)" 7
for workflow in mcr-dap-flow sibling-cargo-locks viewmodel-tests-wasm test-ui-tests; do
	same "$workflow.yml builds with it" \
		"$(grep -c 'bash ci/realise-within-memory.sh nix' ".github/workflows/$workflow.yml")" 1
done

# A limit the job sets itself is a line above the script's, and Nix takes the
# last one.
echo $((10 * gib)) >"$work/cgroup/memory.max"
echo ok >"$work/plan"
rm "$work/settings"
NIX_CONFIG="max-jobs = 3" WORK="$work" CT_CGROUP_DIR="$work/cgroup" \
	bash ci/realise-within-memory.sh "$work/command" >"$work/log" 2>&1
same "10 GiB and the job's own limit: the script's comes last" \
	"$(<"$work/settings")" "max-jobs = 3;max-jobs = 1;cores = 4"

if [ "$failures" -gt 0 ]; then
	echo "realise-within-memory-test: $failures failure(s)" >&2
	exit 1
fi
echo "realise-within-memory-test: all checks passed"
