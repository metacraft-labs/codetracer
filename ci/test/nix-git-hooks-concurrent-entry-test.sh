#!/usr/bin/env bash
# Several dev shells entering checkouts of one repository at the same time
# must all succeed and leave one correct set of Git checks behind.
#
# THE DEFECT. Entering the dev shell runs nix/git-hooks.nix, which rewrites the
# shared hooks directory in several steps: git-hooks.nix's installer uninstalls
# and reinstalls the pre-commit shims, the dispatcher reclaim moves them to
# `<hook>.repro-local` and puts Reprobuild's dispatchers back, and
# `repro hooks ensure` rewrites the managed hooks. Two shells entered together
# interleaved those steps over the same files, and one of them failed with
# "CodeTracer could not install its configured Git checks" -- a CI gate runner
# that starts several `nix develop` steps at once in one checkout hit it.
#
# THE TEST. It runs the real shell-entry code (nix/git-hooks.nix, through the
# same fixture ci/test/nix-git-hooks-test.sh uses: pinned git-hooks.nix module,
# real pre-commit, checker, Git and Repro; nothing is mocked) N times at once,
# released together, against a scratch repository:
#   1. into a fresh repository (first entry);
#   2. into the same repository again (re-entry, the common case);
#   3. half from the main checkout and half from a linked worktree, which shares
#      the hooks directory and still runs the dispatcher reclaim on entry.
# After each round it requires that every entry exited 0 and reported success,
# that the hooks directory is exactly what one sequential entry into a separate
# repository leaves behind (paths normalised), that each pre-commit shim is
# chained once as `<hook>.repro-local` behind its dispatcher, and that the
# configured checker really accepts a clean commit and refuses a bad one.
#
# VACUITY GUARD. The same hook assertions are first run against a repository
# where nothing was installed, and must fail there; and the sequential
# reference must pass them. Otherwise "all entries agree" could be agreement
# on nothing.
#
# Environment: CT_TEST_HOOK_RACE_N (default 8) entries per round;
# CT_TEST_NIX_HOOK_INSTALLER reuses an already-built fixture.
#
# Lane: ci/lint/nix.sh (it needs the host's Nix daemon).
set -euo pipefail
repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
n=${CT_TEST_HOOK_RACE_N:-8}
case "$n" in
'' | *[!0-9]*) echo "FAIL: CT_TEST_HOOK_RACE_N must be a number, got '$n'" >&2 && exit 1 ;;
esac
[ "$n" -ge 2 ] || {
	echo 'FAIL: a race needs at least two entries' >&2
	exit 1
}
installer=${CT_TEST_NIX_HOOK_INSTALLER:-$(nix build --impure --no-link --max-jobs 2 --cores 2 --print-out-paths --expr "import $repo/ci/test/nix-git-hooks-fixture.nix {}")}
config_file=$(bash "$installer" --config-file)
export REPROBUILD_REPRO
REPROBUILD_REPRO=$(bash "$installer" --repro-bin)
# Not under /tmp on a CI runner; see ci/test/nix-git-hooks-test.sh (the Nix
# daemon must see the indirect GC roots the installer registers).
scratch=$(mktemp -d -p "${RUNNER_TEMP:-${TMPDIR:-/tmp}}")
trap 'rm -rf "${scratch:?}"' EXIT
export GIT_CONFIG_GLOBAL="$scratch/gitconfig" GIT_CONFIG_NOSYSTEM=1
export PRE_COMMIT_HOME="$scratch/pre-commit-home"
unset GIT_DIR GIT_INDEX_FILE GIT_WORK_TREE GIT_PREFIX PYTHONPATH
printf '[user]\nname = Hook Tester\nemail = hooks@example.invalid\n[commit]\ngpgsign = false\n[init]\ndefaultBranch = main\n' >"$GIT_CONFIG_GLOBAL"
failures=0
fail() {
	echo "FAIL: $*" >&2
	failures=$((failures + 1))
}
seed_hook_repo() {
	local root=$1
	git init -q "$root"
	mkdir -p "$root/ci/dev"
	cp "$repo"/ci/dev/{should-install-git-hooks,reclaim-hook-dispatchers,git-hooks-path}.sh "$root/ci/dev/"
	printf '.pre-commit-config.yaml\n' >"$root/.gitignore"
	git -C "$root" add .
	git -C "$root" commit -qm seed
}

# hooks_state ROOT: every file in ROOT's hooks directory (samples aside), with
# a symlink's target or a file's mode and content hash, and core.hooksPath;
# ROOT itself is replaced by @ROOT@ so two repositories compare.
hooks_state() {
	local root=$1 hooks f
	hooks=$(git -C "$root" rev-parse --path-format=absolute --git-common-dir)/hooks
	for f in "$hooks"/* "$hooks"/.[!.]*; do
		[ -e "$f" ] || [ -L "$f" ] || continue
		case "$f" in *.sample) continue ;; esac
		if [ -L "$f" ]; then
			printf '%s -> %s\n' "${f##*/}" "$(readlink "$f")"
		else
			printf '%s %s %s\n' "${f##*/}" "$([ -x "$f" ] && echo x || echo -)" "$(sed "s|$root|@ROOT@|g" "$f" | sha256sum | cut -d' ' -f1)"
		fi
	done
	printf 'core.hooksPath=%s\n' "$(git -C "$root" config --get-all core.hooksPath | sed "s|$root|@ROOT@|g" || true)"
}

# check_installed ROOT: the Git checks one shell entry must leave. Prints each
# problem and returns non-zero when there is any.
check_installed() {
	local root=$1 hooks hook_type shim leftover bad=0
	hooks=$(git -C "$root" rev-parse --path-format=absolute --git-common-dir)/hooks
	for hook_type in pre-commit pre-push; do
		if ! grep -q '^# reprobuild hook dispatcher' "$hooks/$hook_type" 2>/dev/null; then
			echo "  $hook_type is not the Reprobuild dispatcher"
			bad=1
		fi
		[ -x "$hooks/$hook_type.repro-managed" ] || {
			echo "  $hook_type.repro-managed is missing"
			bad=1
		}
		shim="$hooks/$hook_type.repro-local"
		if [ "$(grep -c '^# File generated by pre-commit:' "$shim" 2>/dev/null)" != 1 ] ||
			[ "$(grep -c '^ARGS=' "$shim")" != 1 ] ||
			! grep -qxF -- "ARGS=(hook-impl --config=$config_file --hook-type=$hook_type)" "$shim"; then
			echo "  $hook_type.repro-local is not one pre-commit shim pinned to $config_file"
			bad=1
		fi
		# Chained once: the shim must not itself be a dispatcher, and nothing
		# may be chained behind it or left displaced beside it.
		if grep -q 'reprobuild hook dispatcher' "$shim" 2>/dev/null; then
			echo "  $hook_type.repro-local is a dispatcher: the chain loops"
			bad=1
		fi
		for leftover in "$hooks/$hook_type".repro-local.* "$hooks/$hook_type.legacy"; do
			[ ! -e "$leftover" ] || {
				echo "  ${leftover##*/} was left behind"
				bad=1
			}
		done
	done
	return "$bad"
}

# race LABEL DIR...: start one shell entry in each DIR, all released together,
# and require every one to succeed.
race() {
	local label=$1 i dir pids=() go="$scratch/go-$1" failed=0
	shift
	local dirs=("$@")
	for i in "${!dirs[@]}"; do
		dir=${dirs[$i]}
		(
			# The barrier is the test's, not the code under test's: it only
			# makes the entries start together so that they overlap.
			while [ ! -e "$go" ]; do sleep 0.01; done
			cd "$dir" && exec bash "$installer"
		) >"$scratch/$label-$i.log" 2>&1 &
		pids+=("$!")
	done
	touch "$go"
	for i in "${!pids[@]}"; do
		if ! wait "${pids[$i]}"; then
			failed=$((failed + 1))
			echo "--- $label entry $i (${dirs[$i]}) failed:" >&2
			tail -n 15 "$scratch/$label-$i.log" >&2
		elif ! grep -qx 'CodeTracer hook setup completed' "$scratch/$label-$i.log"; then
			failed=$((failed + 1))
			echo "--- $label entry $i exited 0 without completing:" >&2
			tail -n 15 "$scratch/$label-$i.log" >&2
		fi
	done
	echo "$label: $failed of ${#dirs[@]} concurrent entries failed"
	[ "$failed" -eq 0 ] || fail "$label: $failed of ${#dirs[@]} concurrent shell entries failed"
}

# assert_round LABEL ROOT: ROOT's hooks are the reference's, and they work.
assert_round() {
	local label=$1 root=$2 problems
	if ! problems=$(check_installed "$root"); then
		fail "$label: the hooks are not correctly installed:"
		echo "$problems" >&2
	fi
	if ! diff <(cat "$scratch/reference.state") <(hooks_state "$root") >"$scratch/$label.diff"; then
		fail "$label: the hooks differ from one sequential entry's:"
		cat "$scratch/$label.diff" >&2
	fi
	printf 'clean %s\n' "$label" >"$root/clean-$label.txt"
	git -C "$root" add "clean-$label.txt"
	if ! git -C "$root" commit -qm "clean $label" >"$scratch/$label-commit.log" 2>&1 ||
		! grep -q 'trim-trailing-whitespace.*Passed' "$scratch/$label-commit.log"; then
		fail "$label: a clean commit did not pass through the configured checker"
		cat "$scratch/$label-commit.log" >&2
	fi
	printf 'trailing whitespace   \n' >"$root/bad-$label.txt"
	git -C "$root" add "bad-$label.txt"
	if git -C "$root" commit -qm "bad $label" >"$scratch/$label-bad.log" 2>&1 ||
		! grep -q 'trim-trailing-whitespace.*Failed' "$scratch/$label-bad.log"; then
		fail "$label: the configured checker did not refuse a bad commit"
		cat "$scratch/$label-bad.log" >&2
	fi
	git -C "$root" reset -q HEAD -- "bad-$label.txt"
	rm -f "$root/bad-$label.txt"
}

# Vacuity guard and reference.
seed_hook_repo "$scratch/empty"
if check_installed "$scratch/empty" >/dev/null; then
	echo 'FAIL: control: the hook assertions pass on a repository with nothing installed' >&2
	exit 1
fi
echo 'PASS: control: the hook assertions fail when nothing is installed'
seed_hook_repo "$scratch/reference"
(cd "$scratch/reference" && bash "$installer") >"$scratch/reference.log" 2>&1 || {
	cat "$scratch/reference.log" >&2
	echo 'FAIL: control: a single sequential shell entry failed' >&2
	exit 1
}
if ! problems=$(check_installed "$scratch/reference"); then
	echo "$problems" >&2
	echo 'FAIL: control: a single sequential shell entry did not install the hooks' >&2
	exit 1
fi
hooks_state "$scratch/reference" >"$scratch/reference.state"
echo 'PASS: control: a single sequential entry installs the hooks the assertions expect'

seed_hook_repo "$scratch/main"
dirs=()
for ((i = 0; i < n; i++)); do dirs+=("$scratch/main"); done
race fresh "${dirs[@]}"
assert_round fresh "$scratch/main"
race reentry "${dirs[@]}"
assert_round reentry "$scratch/main"
git -C "$scratch/main" worktree add -q --detach "$scratch/wt" HEAD
dirs=()
for ((i = 0; i < n; i++)); do
	if ((i % 2)); then dirs+=("$scratch/wt"); else dirs+=("$scratch/main"); fi
done
race worktrees "${dirs[@]}"
assert_round worktrees "$scratch/main"

if [ "$failures" -ne 0 ]; then
	echo "FAIL: $failures check(s) failed with $n concurrent shell entries per round" >&2
	exit 1
fi
echo "PASS: $n concurrent shell entries per round, three rounds, all succeeded and left the reference hooks"
