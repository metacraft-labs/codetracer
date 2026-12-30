#!/usr/bin/env bash
# =============================================================================
# Contract: at the revision codetracer's `repro.lock` pins, a recorder that
# `scripts/build-siblings.sh` builds through `repro exec <recorder>` gets, in
# that environment, every tool its build command runs.
#
#   bash ci/test/build-siblings-recorder-tools-test.sh
#
# WHY THIS FILE EXISTS
#   A Linux parity run of `just test-gui` and `just test-launcher-recorder-e2e`
#   in a workspace provisioned from the lock failed in build-siblings with
#   `uv: command not found` (exit 127): the python recorder's entry runs
#   `just dev` (`uv run … maturin develop`), and the revision repro.lock
#   pinned (e8c0672b) had no `devEnv:` block, so `repro exec` in it put
#   neither `uv` nor `maturin` on PATH (codetracer-pm issue
#   2026-11-24-the-linux-parity-lanes-need-uv-and-seven-repos-no-recipe-or-
#   lock-declares; the recorder's own defect and fix: codetracer-pm issue
#   2026-11-22-python-recorder-repro-exec-has-no-uv-or-maturin-under-strict-
#   path-mode, codetracer-python-recorder 8354b07). The tools belong to the
#   recorder's recipe, not codetracer's dev shell: build-siblings enters the
#   recorder's environment, so declaring `uv` in codetracer's repro.nim would
#   change nothing. What codetracer controls is which revision it pins, and
#   this test holds that revision to providing them.
#
# WHAT IT DOES
#   For each entry of TOOLS (recorder, then the tools its build-siblings
#   command runs by name), it reads the recorder's pin from repro.lock, checks
#   that revision out into a temporary detached worktree of the sibling
#   checkout, placed beside codetracer (and removed afterwards), and runs `repro exec <worktree> -- command -v
#   <tool>` for each tool. A tool that is not found fails the test, naming the
#   recorder, the revision and the tool. The sibling's own checkout is never
#   moved.
#   Needs the real `repro`, git, and the recorder checked out beside
#   codetracer with the pinned commit in its history (`git fetch` it if not).
#   Network and Nix: the recorder's dev shell is realised the first time
#   (minutes); later runs take about a minute per recorder.
#
# Mocks: none.
# =============================================================================
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WS_ROOT="$(cd "$REPO_ROOT/.." && pwd)"

# <recorder repo>:<tools its build-siblings command runs, space-separated>.
# Keep in step with the entry in scripts/build-siblings.sh: the python entry
# runs `just dev`, whose recipe runs `uv run … maturin develop --uv`.
TOOLS=(
	"codetracer-python-recorder:just uv maturin"
)

failures=0
pass() { echo "  ok   $*"; }
fail() {
	echo "  FAIL $*" >&2
	failures=$((failures + 1))
}

for tool in repro git; do
	if ! command -v "$tool" >/dev/null 2>&1; then
		echo "FAIL: '$tool' is not on PATH (just test-build-siblings-recorder-tools)" >&2
		exit 1
	fi
done

SCRATCH="$(mktemp -d)"
WORKTREES=()
cleanup() {
	local wt
	for wt in "${WORKTREES[@]}"; do
		git -C "${wt%%|*}" worktree remove --force "${wt#*|}" >/dev/null 2>&1 || true
	done
	rm -rf "$SCRATCH"
}
trap cleanup EXIT

# lock_rev <repo>: the revision repro.lock pins for <repo>, or empty.
lock_rev() {
	local re="\\{ name = \"$1\", coord_kind = \"vcs\", url = \"[^\"]*\", revision = \"([0-9a-f]+)\"" line
	while IFS= read -r line || [ -n "$line" ]; do
		if [[ $line =~ $re ]]; then
			printf '%s' "${BASH_REMATCH[1]}"
			return 0
		fi
	done <"$REPO_ROOT/repro.lock"
}

for spec in "${TOOLS[@]}"; do
	repo="${spec%%:*}"
	tools="${spec#*:}"
	echo "== $repo: the tools its build-siblings entry runs, at the pinned revision"
	rev="$(lock_rev "$repo")"
	if [ -z "$rev" ]; then
		fail "$repo: repro.lock pins no revision for it"
		continue
	fi
	src="$WS_ROOT/$repo"
	if ! git -C "$src" rev-parse --git-dir >/dev/null 2>&1; then
		fail "$repo: no checkout at $src; clone it beside codetracer (repro develop --all --only=$repo --into=$WS_ROOT)"
		continue
	fi
	if ! git -C "$src" cat-file -e "$rev^{commit}" 2>/dev/null; then
		fail "$repo: the pinned commit ${rev:0:12} is not in $src; run git -C $src fetch"
		continue
	fi
	# Beside the siblings, not under $SCRATCH: the recorder's repro.nim
	# imports `../codetracer-trace-format-nim/…`, so a checkout anywhere else
	# cannot even load its recipe (the same rule as for a codetracer
	# worktree: AGENTS.md, "Where a checkout — or a worktree — has to live").
	wt="$WS_ROOT/.tools-probe-$repo-$$"
	if ! git -C "$src" worktree add -q --detach "$wt" "$rev" </dev/null >"$SCRATCH/$repo.worktree.log" 2>&1; then
		fail "$repo: cannot check ${rev:0:12} out into a worktree: $(tail -n 3 "$SCRATCH/$repo.worktree.log")"
		continue
	fi
	WORKTREES+=("$src|$wt")
	log="$SCRATCH/$repo.exec.log"
	# One `repro exec`, printing one line per tool: `<tool> <path>` or
	# `<tool> MISSING`. Entering the environment is the slow part, so the
	# tools are probed in a single entry.
	# $tools is split on purpose: one probe argument per tool name.
	# shellcheck disable=SC2016,SC2086 # $@ is expanded by the inner bash
	if ! repro exec "$wt" -- bash -c 'for t in "$@"; do p="$(command -v "$t")" && echo "$t $p" || echo "$t MISSING"; done' probe $tools \
		>"$SCRATCH/$repo.tools" 2>"$log"; then
		fail "$repo at ${rev:0:12}: repro exec failed: $(tail -n 5 "$log" | tr '\n' ' ')"
		continue
	fi
	for t in $tools; do
		found="$(awk -v t="$t" '$1 == t { print $2; exit }' "$SCRATCH/$repo.tools")"
		if [ -z "$found" ]; then
			fail "$repo at ${rev:0:12}: the probe printed nothing for '$t': $(cat "$SCRATCH/$repo.tools")"
		elif [ "$found" = MISSING ]; then
			fail "$repo at ${rev:0:12}: '$t' is not on PATH inside repro exec, so build-siblings' build of it fails with '$t: command not found'; pin a revision whose recipe provides it (repro lock update $repo --to <rev>)"
		else
			pass "$repo at ${rev:0:12}: $t -> $found"
		fi
	done
done

echo
if [ "$failures" -ne 0 ]; then
	echo "build-siblings recorder tools: $failures check(s) failed" >&2
	exit 1
fi
echo "build-siblings recorder tools: all checks passed"
