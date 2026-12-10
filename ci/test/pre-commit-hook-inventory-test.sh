#!/usr/bin/env bash
#
# pre-commit-hook-inventory-test.sh -- the local gate's inventory, and a real
# push through it.
#
# The local gate is what a commit and a push run on the developer's machine:
# the hooks nix/pre-commit.nix declares, on the staged files at commit time and
# over the pushed range at push time. It is kept to a few minutes, and the push
# half of it runs lint-nim's fast gates (`ci/lint/nim.sh --fast`), so a Nim
# change that breaks an import boundary is refused before it reaches the
# remote, not only by the `lint-nim` CI job after it has.
#
# THE DEFECT THIS PINS. nix/pre-commit.nix declared no hook in the pre-push
# stage. A ViewModel module that imports a view, committed and pushed with
# `git push --dry-run`, ran trim-trailing-whitespace and
# check-added-large-files (the two built-ins git-hooks.nix gives a pre-push
# stage) and nothing else, and the push went through. No hook recorded how long
# it takes, either, so nothing kept the local gate light.
#
# 1. THE INVENTORY. ci/test/pre-commit-hook-inventory.py reads the declaration
#    with the evaluator the non-Nix hook path uses (ci/dev/portable-pre-commit.py,
#    which `compare` holds in lockstep with git-hooks.nix) and checks both
#    rules -- a pre-push hook that runs lint-nim's fast gates on the paths they
#    read, and a measured duration in every hook's declaration -- then breaks
#    each rule in a copy and requires the copy to be refused.
#
# 2. THE PUSH ITSELF. In a scratch repository holding this checkout's src/ and
#    ci/ (everything the fast gates read), the pre-push hook is installed with
#    the real pre-commit framework from the config that declaration renders,
#    and `git push --dry-run` is run three times against a local bare remote:
#
#      - a ViewModel module importing a view: REFUSED, and the front-end
#        layering gate is the step that failed;
#      - a harmless edit to the same module: the fast gates run and pass, so
#        the hook does not refuse every push (which would make the refusal
#        above evidence of nothing);
#      - a change outside src/ and ci/: the fast gates are skipped, because
#        nothing they read changed.
#
#    The scratch copy also proves the fast gates need nothing outside src/
#    and ci/ -- what the hook's `files` pattern assumes.
#
# Needs bash, git, tar, python3 >= 3.9 and the pre-commit framework on PATH
# (the lint shell, `nix develop .#lint`, carries it). Without the framework the
# push half FAILS with the remedy rather than skipping: the push is what the
# defect was about. No network; about 40 s on a 4-vCPU VM, almost all of it the
# fast gates running twice.
#
# Run: bash ci/test/pre-commit-hook-inventory-test.sh
# Lane: ci/lint/bash.sh

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
INVENTORY="$REPO_ROOT/ci/test/pre-commit-hook-inventory.py"
RUNNER="$REPO_ROOT/ci/dev/portable-pre-commit.py"

# The step name the push half looks for when the planted import is refused:
# ci/lint/nim.sh's front-end layering gate, which the fast mode runs.
LAYERING_STEP="Front-end layering: the tree matches its baseline"

suite_python=
for candidate in "${PYTHON:-}" python3 python; do
	if [ -n "$candidate" ] && command -v "$candidate" >/dev/null 2>&1 &&
		"$candidate" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)' >/dev/null 2>&1; then
		suite_python=$candidate
		break
	fi
done
if [ -z "$suite_python" ]; then
	echo "FAIL: no Python >= 3.9; this suite cannot run" >&2
	exit 2
fi

assertions=0
failures=0
ok() {
	assertions=$((assertions + 1))
	printf '  ok   %s\n' "$1"
}
fail() {
	assertions=$((assertions + 1))
	failures=$((failures + 1))
	printf '  FAIL %s\n' "$1"
	if [ "$#" -gt 1 ]; then
		shift
		printf '%s\n' "$@" | sed 's/^/         | /'
	fi
}

tmp_root="$(mktemp -d)"
cleanup() { rm -rf "$tmp_root"; }
trap cleanup EXIT

# Everything this suite starts -- git, pre-commit, the fast gates -- gets a
# scratch CodeTracer state, not the developer's.
export CODETRACER_HOME="$tmp_root/codetracer-home"
mkdir -p "$CODETRACER_HOME"

# The evaluator reads CODETRACER_PRE_COMMIT_NIX in place of nix/pre-commit.nix
# (its own suite points it at fixtures). This suite is about the checkout's
# declaration, so an inherited value would check some other file and pass.
unset CODETRACER_PRE_COMMIT_NIX

# ---------------------------------------------------------------------------
echo "1. the inventory: what nix/pre-commit.nix declares"

set +e
inventory_out="$("$suite_python" "$INVENTORY" --hook-name-to "$tmp_root/lint-hook-name" 2>&1)"
inventory_rc=$?
set -e
printf '%s\n' "$inventory_out" | sed 's/^/  | /'
if [ "$inventory_rc" -eq 0 ]; then
	ok "the declaration keeps both rules, and every rule's control is refused"
else
	fail "the declaration keeps both rules (pre-commit-hook-inventory.py exited $inventory_rc)"
fi
lint_hook_name=""
if [ -s "$tmp_root/lint-hook-name" ]; then
	lint_hook_name="$(head -n 1 "$tmp_root/lint-hook-name")"
fi

# ---------------------------------------------------------------------------
echo
echo "2. the push: git push --dry-run through the real pre-push hook"

# A git hook that runs this suite exports GIT_DIR and friends, and with them
# every `git -C <scratch>` below would act on the developer's repository.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY \
	GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR GIT_PREFIX
# The developer's own git configuration (a global core.hooksPath, signing)
# would change what the scratch repository does; give it none.
export GIT_CONFIG_GLOBAL="$tmp_root/gitconfig" GIT_CONFIG_NOSYSTEM=1
: >"$GIT_CONFIG_GLOBAL"
# pre-commit's own store (its database and logs), kept out of ~/.cache.
export PRE_COMMIT_HOME="$tmp_root/pre-commit-home"
# pre-commit's switches a developer's shell may carry: SKIP names hooks not to
# run (SKIP=lint-nim-fast would let the planted import through as "Skipped"),
# and PRE_COMMIT_COLOR=always would put escape codes inside the
# `<name>....<result>` lines the arms below read.
unset SKIP
export PRE_COMMIT_COLOR=never

push_half() {
	local pre_commit_bin
	if ! pre_commit_bin="$(command -v pre-commit)"; then
		fail "the pre-commit framework is on PATH" \
			"The push half drives the real framework. It is in the lint shell" \
			"(nix develop .#lint); elsewhere: python3 -m pip install --user pre-commit==4.3.0"
		return
	fi
	echo "  ($("$pre_commit_bin" --version) at $pre_commit_bin)"

	if ! "$suite_python" "$RUNNER" generate >"$tmp_root/pre-commit-config.yaml" 2>"$tmp_root/generate.err"; then
		fail "nix/pre-commit.nix renders to a pre-commit config" "$(cat "$tmp_root/generate.err")"
		return
	fi

	local repo="$tmp_root/repo" remote="$tmp_root/remote.git"
	mkdir -p "$repo"
	# src/ and ci/ as they are on disk: tracked files, plus new ones not yet
	# added, so the suite checks the change being made and not only HEAD.
	(cd "$REPO_ROOT" && git ls-files -z --cached --others --exclude-standard -- src ci |
		tar --null --no-recursion --ignore-failed-read -T - -cf - 2>/dev/null) |
		tar -xf - -C "$repo"
	git -C "$repo" init -q -b main
	git -C "$repo" config user.name hook-inventory
	git -C "$repo" config user.email hook-inventory@example.invalid
	git -C "$repo" config commit.gpgsign false
	git -C "$repo" add -A
	git -C "$repo" commit -q -m base
	git init -q --bare "$remote"
	git -C "$repo" remote add origin "$remote"
	git -C "$repo" push -q origin main # before any hook is installed
	local base
	base="$(git -C "$repo" rev-parse HEAD)"

	local install_out
	if ! install_out="$(cd "$repo" && "$pre_commit_bin" install \
		--config "$tmp_root/pre-commit-config.yaml" --hook-type pre-push 2>&1)"; then
		fail "pre-commit installs the pre-push hook" "$install_out"
		return
	fi

	# A ViewModel module and a view, found rather than named, so renaming
	# either does not quietly turn the planted import into an import of
	# nothing.
	local importer view
	# (`sed -n 1p` reads to the end, so no stage of the pipeline is cut off.)
	importer="$(cd "$repo" && find src/frontend/headless_app -maxdepth 1 -name '*.nim' | sort | sed -n 1p)"
	view="$(cd "$repo" && find src/frontend/viewmodel/views -maxdepth 1 -name '*.nim' | sort | sed -n 1p)"
	if [ -z "$importer" ] || [ -z "$view" ]; then
		fail "the tree has a ViewModel module and a view to plant an import between" \
			"importer: ${importer:-<none>}" "view: ${view:-<none>}"
		return
	fi
	local view_module
	view_module="$(basename "$view" .nim)"

	# push <expect: pass|refuse> <label> <ERE that must match a line of the output>
	push() {
		local expect="$1" label="$2" needle="$3" out rc
		git -C "$repo" add -A
		git -C "$repo" commit -q -m "$label"
		set +e
		out="$(cd "$repo" && git push --dry-run origin HEAD:main 2>&1)"
		rc=$?
		set -e
		local found=0
		if grep -Eq -- "$needle" <<<"$out"; then
			found=1
		fi
		local wanted=accepted
		[ "$expect" = pass ] || wanted=refused
		if [ "$expect" = pass ] && [ "$rc" -eq 0 ] && [ "$found" -eq 1 ]; then
			ok "$label: pushed"
		elif [ "$expect" = refuse ] && [ "$rc" -ne 0 ] && [ "$found" -eq 1 ]; then
			ok "$label: refused"
		else
			fail "$label: expected the push to be $wanted, with a line matching /$needle/" \
				"git push exited $rc; its output:" "$out"
		fi
		git -C "$repo" reset -q --hard "$base"
	}

	local hook_line
	if [ -n "$lint_hook_name" ]; then
		# pre-commit prints `<name>....<result>`, the name as declared; every
		# ERE metacharacter in it is escaped. (`$` is listed last in the
		# bracket so the sed program cannot be read as a `$(...)` expansion.)
		hook_line="^$(printf '%s' "$lint_hook_name" | sed 's/[][\.*^()+?{}|$]/\\&/g')\.*"
	else
		hook_line="^<no lint-nim pre-push hook is declared>"
	fi

	printf '\nimport ../viewmodel/views/%s\n' "$view_module" >>"$repo/$importer"
	push refuse "a ViewModel module importing a view ($importer -> $view)" \
		"FAILED \(${LAYERING_STEP}"

	printf '\n# hook-inventory: a change that keeps every boundary\n' >>"$repo/$importer"
	push pass "a harmless edit to the same module" "${hook_line}Passed$"

	echo "outside the gates' inputs" >"$repo/NOTES.txt"
	push pass "a change outside src/ and ci/" "${hook_line}\(no files to check\)Skipped$"
}
push_half

echo
if [ "$failures" -ne 0 ]; then
	echo "pre-commit-hook-inventory-test: $failures of $assertions assertions FAILED"
	exit 1
fi
echo "pre-commit-hook-inventory-test: all $assertions assertions passed"
