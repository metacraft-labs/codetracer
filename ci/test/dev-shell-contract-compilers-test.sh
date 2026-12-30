#!/usr/bin/env bash
#
# dev-shell-contract-compilers-test.sh -- circom, cargo-stylus, forc, miden,
# cargo-build-sbf and sui are in devShells.full and in neither
# devShells.default nor devShells.ci, `full` and `default` differ in nothing
# else, and what compiles contracts enters `full`.
#
# A machine without our binary cache builds a dev shell from source, and these
# are most of that work (`contractCompilers` in nix/shells/main.nix). One of
# them back in `default` or `ci` would cost every job hours; one missing from `full`
# would leave the recorder tests without a compiler.
#
# Evaluates the shells and builds nothing.
#
#   bash ci/test/dev-shell-contract-compilers-test.sh
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
COMPILERS=(cargo-build-sbf cargo-stylus circom forc miden sui)
failures=0
check() { # check NAME CONDITION...
	local name="$1"
	shift
	if "$@"; then echo "  ok   $name"; else
		echo "  FAIL $name" >&2
		failures=$((failures + 1))
	fi
}

# The names of a shell's packages, versions left out, one per line.
packages_of() {
	nix eval --raw "$REPO#devShells.x86_64-linux.$1" --apply \
		's: builtins.concatStringsSep "\n" (map (p: p.pname or p.name or "unnamed") s.nativeBuildInputs) + "\n"' | sort
}
default="$(packages_of default)"
full="$(packages_of full)"
ci="$(packages_of ci)"
hook_of() { nix eval --raw "$REPO#devShells.x86_64-linux.$1.shellHook"; }

check "both shells were read" test "$(wc -l <<<"$default")" -gt 50
check "full is default and the compilers" \
	test "$(comm -13 <(echo "$default") <(echo "$full"))" = "$(printf '%s\n' "${COMPILERS[@]}")"
check "default has nothing that full lacks" \
	test -z "$(comm -23 <(echo "$default") <(echo "$full"))"
check "ci was read" test "$(wc -l <<<"$ci")" -gt 50
check "ci has none of the compilers" \
	test -z "$(comm -12 <(echo "$ci") <(printf '%s\n' "${COMPILERS[@]}"))"
check "both shells run the same hook" test "$(hook_of default)" = "$(hook_of full)"

# Who needs them: the recorder lanes, the scenario lanes and a developer.
enters_full() { # enters_full FILE COMMAND: every line that runs COMMAND in a dev shell names `full`
	local lines
	lines="$(grep -F -- "$2" "$REPO/$1" | grep -F 'nix develop')" || return 1
	! grep -vqF 'devShells.x86_64-linux.full ' <<<"$lines"
}
check "the recorder siblings are built in full" \
	enters_full .github/actions/build-recorder-sibling/action.yml 'ci/test/build-recorder-siblings.sh'
# cross-repo-tests.yml has a build step for each recorder of the justfile's
# list, in its order.
recorders_of_justfile() { sed -n 's/^recorder_siblings := "\(.*\)"$/\1/p' "$REPO/justfile" | tr ' ' '\n'; }
recorders_of_workflow() { sed -n 's/^          recorder: \(codetracer-[a-z-]*-recorder\)$/\1/p' "$REPO/.github/workflows/cross-repo-tests.yml"; }
check "the justfile names the recorder siblings" test "$(recorders_of_justfile | wc -l)" -gt 10
check "each recorder sibling has its build step" test "$(recorders_of_workflow)" = "$(recorders_of_justfile)"
check "the recorder tests run in full" \
	enters_full .github/workflows/cross-repo-tests.yml 'just test-recorder-siblings'
check "the scenario lanes run in full" \
	enters_full .github/workflows/scenario-lanes.yml "--command bash -c '"
check "direnv enters full" grep -qF "use flake '.?submodules=1#full'" "$REPO/.envrc"

if [ "$failures" -gt 0 ]; then
	echo "dev-shell-contract-compilers-test: $failures failure(s)" >&2
	exit 1
fi
echo "dev-shell-contract-compilers-test: all checks passed"
