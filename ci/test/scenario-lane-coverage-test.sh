#!/usr/bin/env bash
#
# scenario-lane-coverage-test.sh — the contract suite for
# ci/test/scenario-lane-coverage.py.
#
# A scenario runs in CI only when a lane lists it AND a workflow runs that
# lane. The coverage check once asked only the first: no workflow runs the
# emacs, nvim or zgui lane, so five editor-hosted scenarios that only the emacs
# and nvim lanes list ran nowhere, and the check passed. This suite copies the
# check into synthetic trees (scenarios, lanes, no-lane.tsv and
# .github/workflows), where it judges exactly what it judges in the repository,
# and holds it to the rule, by name:
#
#   1. a scenario only in a lane no workflow runs is refused, naming the lane;
#   2. a no-lane.tsv row for it is accepted, and refused once a workflow runs
#      the lane (the row has gone stale);
#   3. each way a workflow runs a lane counts: `ci/test/scenarios.sh lane X`,
#      `just scenario-lane X` and `just scenario-lane-xvfb X`, inside a
#      `bash -c '...'` too, and through `$LANE` or `${{ matrix.lane }}` filled
#      by the job's env, its matrix or a legs table (scenario-lanes.yml's form);
#   4. a lane a workflow only mentions (a comment, a step's name) counts not;
#   5. a lane command whose lane the workflow does not name fails, by line;
#   6. what the check refused before it still refuses: a scenario in no lane,
#      a row whose file does not exist, a row with no reason.
#
# Then, on the tree as committed: the check passes, and every no-lane.tsv row
# is needed (without it the check fails, naming the file).
#
# Pure bash and python3 over mktemp trees: no build, no network, seconds.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
check_py="ci/test/scenario-lane-coverage.py"

failures=0
checks=0
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

# expect NAME WANT_STATUS GOT_STATUS OUTPUT [NEEDLE...] [-- ABSENT...]
# Each NEEDLE must be in OUTPUT; after `--`, each ABSENT must not be.
expect() {
	local name="$1" want="$2" got="$3" output="$4"
	shift 4
	checks=$((checks + 1))
	local ok=1 absent=0 needle
	if [ "${got}" != "${want}" ]; then
		ok=0
		echo "  [FAILED] ${name}: expected exit ${want}, got ${got}"
	fi
	for needle in "$@"; do
		if [ "${needle}" = "--" ]; then
			absent=1
		elif grep -qF -- "${needle}" <<<"${output}"; then
			if [ "${absent}" = 1 ]; then
				ok=0
				echo "  [FAILED] ${name}: output mentions '${needle}'"
			fi
		elif [ "${absent}" = 0 ]; then
			ok=0
			echo "  [FAILED] ${name}: output does not mention '${needle}'"
		fi
	done
	if [ "${ok}" = 1 ]; then
		echo "  [OK] ${name}"
	else
		failures=$((failures + 1))
		printf '%s\n' "${output}" | sed 's/^/        | /'
	fi
}

# tree NAME — a synthetic repository under ${work}/NAME, with the check under
# test at its place: scenarios area/{in-ran,in-idle,in-both}.yaml; lane `ran`
# lists in-ran and in-both, lane `idle` in-idle and in-both; no-lane.tsv has
# no rows; one workflow, ci.yml, runs `ran`. Sets ${root}.
tree() {
	root="${work}/$1"
	local scenarios="${root}/src/tests/scenarios" name
	mkdir -p "${root}/ci/test" "${scenarios}/area" "${scenarios}/lanes" \
		"${root}/.github/workflows"
	cp "${repo_root}/${check_py}" "${root}/${check_py}"
	for name in in-ran in-idle in-both; do
		printf 'scenario: 1\nname: area/%s\n' "${name}" >"${scenarios}/area/${name}.yaml"
	done
	lane ran in-ran in-both
	lane idle in-idle in-both
	printf '# reasons\nscenario\twhy\n' >"${scenarios}/lanes/no-lane.tsv"
	workflow ci.yml <<'YAML'
on: [push]
jobs:
  ran:
    runs-on: ubuntu-latest
    steps:
      - name: The ran lane
        run: just scenario-lane ran
YAML
}

# lane NAME SCENARIO... — ${root}'s NAME.lane.yaml, listing area/SCENARIO.yaml.
lane() {
	local file="${root}/src/tests/scenarios/lanes/$1.lane.yaml" scenario
	printf 'lane: 1\nname: %s\npack: ../pack/codetracer.pack.yaml\napplicable:\n' "$1" >"${file}"
	shift
	for scenario in "$@"; do
		printf '  - ../area/%s.yaml\n' "${scenario}" >>"${file}"
	done
	printf 'unsupported: []\n' >>"${file}"
}

# workflow FILE — ${root}'s .github/workflows/FILE, from stdin.
workflow() {
	cat >"${root}/.github/workflows/$1"
}

# row SCENARIO WHY — a no-lane.tsv row in ${root}.
row() {
	printf '%s\t%s\n' "$1" "$2" >>"${root}/src/tests/scenarios/lanes/no-lane.tsv"
}

# check — runs ${root}'s check; sets ${out} and ${status}.
check() {
	out="$(python3 "${root}/${check_py}" 2>&1)"
	status=$?
}

echo "=== ci/test/scenario-lane-coverage.py contract suite ==="

# 1. The defect: `idle` is listed, and no workflow runs it.
tree only-idle
check
expect "a scenario only in a lane no workflow runs is refused, naming the lane" \
	1 "${status}" "${out}" \
	"area/in-idle.yaml: listed only by idle.lane.yaml, which no workflow runs" \
	-- "area/in-both.yaml" "area/in-ran.yaml"

# 2. Named in no-lane.tsv, it passes until a workflow runs its lane.
tree gap-row
row area/in-idle.yaml "Gap: only the idle lane lists it, and no workflow runs that lane."
check
expect "a no-lane.tsv row for it is accepted" 0 "${status}" "${out}" \
	"lanes no workflow runs: idle"

workflow idle.yml <<'YAML'
on: [push]
jobs:
  idle:
    runs-on: ubuntu-latest
    steps:
      - run: bash ci/test/scenarios.sh lane idle
YAML
check
expect "the row is refused once a workflow runs the lane" 1 "${status}" "${out}" \
	"no-lane.tsv names area/in-idle.yaml, which idle.lane.yaml (run by idle.yml) lists"

# 3. Each way a workflow runs a lane counts. ${form} numbers the trees.
form=0
runs_idle() {
	form=$((form + 1))
	tree "form-${form}"
	workflow idle.yml
	check
	expect "a workflow runs a lane with $1" 0 "${status}" "${out}" \
		"lanes a workflow runs: idle, ran"
}

runs_idle "ci/test/scenarios.sh lane <lane>, on the run: line" <<'YAML'
on: [push]
jobs:
  idle:
    runs-on: ubuntu-latest
    steps:
      - run: ci/test/scenarios.sh lane idle
YAML

runs_idle "just scenario-lane <lane>, in a run: | block" <<'YAML'
on: [push]
jobs:
  idle:
    runs-on: ubuntu-latest
    steps:
      - name: The idle lane
        run: |
          just scenario-build dvs stage terminal
          just scenario-lane idle
YAML

runs_idle 'just scenario-lane-xvfb "<lane>", quoted' <<'YAML'
on: [push]
jobs:
  idle:
    runs-on: ubuntu-latest
    steps:
      - run: just scenario-lane-xvfb "idle"
YAML

runs_idle "a lane command inside bash -c '...'" <<'YAML'
on: [push]
jobs:
  idle:
    runs-on: ubuntu-latest
    steps:
      - name: In the dev shell
        run: >-
          nix develop .#default --command bash -c 'set -e;
            just scenario-lane idle'
YAML

runs_idle "\"\$LANE\" from the step's env and the job's matrix list" <<'YAML'
on: [push]
jobs:
  lanes:
    runs-on: ubuntu-latest
    strategy:
      matrix:
        lane: [ran, idle]
    steps:
      - env:
          LANE: ${{ matrix.lane }}
        run: just scenario-lane-xvfb "$LANE"
YAML

# shellcheck disable=SC2016 # a literal shell variable in the label, nothing to expand
runs_idle '"$LANE" from a legs table the matrix is built from' <<'YAML'
on: [push]
jobs:
  legs:
    runs-on: ubuntu-latest
    outputs:
      include: ${{ steps.legs.outputs.include }}
    steps:
      - id: legs
        run: |
          cat >legs.yml <<'TABLE'
          - {leg: ran-1-of-1, lane: ran, shard: ""}
          - {leg: idle-1-of-2, lane: idle, shard: 1/2}
          - {leg: idle-2-of-2, lane: idle, shard: 2/2}
          TABLE
          echo "include=$(yq -o=json -I0 . legs.yml)" >>"$GITHUB_OUTPUT"
  lanes:
    needs: legs
    runs-on: ubuntu-latest
    strategy:
      matrix:
        include: ${{ fromJSON(needs.legs.outputs.include) }}
    steps:
      - name: Scenarios
        env:
          SCENARIO_LANE_SHARD: ${{ matrix.shard }}
          LANE: ${{ matrix.lane }}
        run: |
          nix develop --command bash -c '
            just scenario-lane-xvfb "$LANE"'
YAML

# shellcheck disable=SC2016 # a literal GitHub expression in the label, nothing to expand
runs_idle '${{ matrix.lane }} in the command, from matrix include entries' <<'YAML'
on: [push]
jobs:
  lanes:
    runs-on: ubuntu-latest
    strategy:
      matrix:
        include:
          - lane: idle
            shard: 1/1
    steps:
      - run: bash ci/test/scenarios.sh lane ${{ matrix.lane }}
YAML

runs_idle "\${LANE} from the job's env" <<'YAML'
on: [push]
jobs:
  idle:
    runs-on: ubuntu-latest
    env:
      LANE: "idle"
    steps:
      - run: |
          bash ci/test/scenarios.sh lane ${LANE} # the idle lane
YAML

# 4. Prose runs nothing.
tree mentions
workflow idle.yml <<'YAML'
on: [push]
jobs:
  idle:
    runs-on: ubuntu-latest
    # just scenario-lane idle
    defaults:
      run:
        working-directory: just scenario-lane idle
    steps:
      - name: just scenario-lane idle
        run: |
          # bash ci/test/scenarios.sh lane idle
          echo "the idle lane"  # just scenario-lane-xvfb idle
YAML
check
expect "a lane a workflow only mentions does not count" 1 "${status}" "${out}" \
	"area/in-idle.yaml: listed only by idle.lane.yaml, which no workflow runs"

# 5. A lane command whose lane the workflow does not say.
tree unresolved
workflow idle.yml <<'YAML'
on:
  workflow_call:
    inputs:
      lane: { type: string }
jobs:
  idle:
    runs-on: ubuntu-latest
    steps:
      - run: just scenario-lane "$FLAVOUR"
      - run: just scenario-lane ${{ inputs.lane }}
YAML
check
# shellcheck disable=SC2016 # literal workflow text in the needles, nothing to expand
expect "a lane command the check cannot resolve fails, naming the line" \
	1 "${status}" "${out}" \
	'.github/workflows/idle.yml:9: runs the lane "$FLAVOUR"' \
	'.github/workflows/idle.yml:10: runs the lane ${{ inputs.lane }}'

# 6. The refusals the check had before.
tree in-no-lane
printf 'scenario: 1\nname: area/unlisted\n' >"${root}/src/tests/scenarios/area/unlisted.yaml"
row area/in-idle.yaml "Gap: only the idle lane lists it."
check
expect "a scenario in no lane is refused" 1 "${status}" "${out}" \
	"area/unlisted.yaml: in no lane, and no-lane.tsv does not say why"

tree missing-file
row area/in-idle.yaml "Gap: only the idle lane lists it."
row area/gone.yaml "Ran somewhere once."
check
expect "a row whose file does not exist is refused" 1 "${status}" "${out}" \
	"no-lane.tsv names area/gone.yaml, which does not exist"

tree no-reason
row area/in-idle.yaml "  "
check
expect "a row with no reason is refused" 1 "${status}" "${out}" \
	"area/in-idle.yaml gives no reason"

# 7. The tree as committed.
out="$(python3 "${repo_root}/${check_py}" 2>&1)"
status=$?
expect "the committed tree passes" 0 "${status}" "${out}" "scenario-lane-coverage: ok"

# Each no-lane.tsv row is needed: in a copy of the tree without it, the check
# fails and names the row's file.
root="${work}/committed"
mkdir -p "${root}/ci/test" "${root}/src/tests" "${root}/.github"
cp "${repo_root}/${check_py}" "${root}/${check_py}"
cp -R "${repo_root}/src/tests/scenarios" "${root}/src/tests/"
cp -R "${repo_root}/.github/workflows" "${root}/.github/"
tsv="${repo_root}/src/tests/scenarios/lanes/no-lane.tsv"
rows=0
while IFS= read -r scenario; do
	rows=$((rows + 1))
	awk -F'\t' -v drop="${scenario}" '$1 != drop' "${tsv}" \
		>"${root}/src/tests/scenarios/lanes/no-lane.tsv"
	check
	expect "without its no-lane.tsv row, ${scenario} fails the check" 1 "${status}" "${out}" \
		"${scenario}: "
done < <(awk -F'\t' '!/^#/ && NF && $1 != "scenario" { print $1 }' "${tsv}")
if [ "${rows}" = 0 ]; then
	failures=$((failures + 1))
	echo "  [FAILED] no-lane.tsv has no rows to check"
fi

echo
if [ "${failures}" != 0 ]; then
	echo "scenario-lane-coverage-test: ${failures} of ${checks} checks FAILED"
	exit 1
fi
echo "scenario-lane-coverage-test: all ${checks} checks passed"
