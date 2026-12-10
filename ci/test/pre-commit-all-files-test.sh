#!/usr/bin/env bash
#
# pre-commit-all-files-test.sh -- the committed tree passes every hook
# nix/pre-commit.nix declares, run over ALL files, and no fixer hook rewrites
# a committed file.
#
#   bash ci/test/pre-commit-all-files-test.sh
#
# WHY A WHOLE-TREE RUN
# --------------------
# A hook checks only the files a commit stages. A file no commit has touched
# since a hook began to apply to it is never checked, so its findings stay on
# the branch. Measured on `agents` at 67e14451a (2026-12-10), the whole-tree
# run `pre-commit run --all-files --hook-stage pre-commit` failed seven hooks
# (findings from shellcheck in 7 scripts, cspell in 4 Markdown files and
# markdownlint in 2), and the fixer hooks (end-of-file-fixer, shfmt,
# trim-trailing-whitespace, taplo, markdownlint --fix) rewrote 40 tracked
# files. No commit-time run saw any of it. `prek run --all-files` and
# `pre-commit run --all-files` make this same run.
#
# A FIXER'S REWRITE IS A FINDING. A fixer that changes a committed file says
# the file is not committed in its formatted form: pre-commit fails the hook,
# and the next commit that touches the file carries a diff its author did not
# write. It can also hide a finding. pre-commit runs the hooks in id order, so
# the shellcheck hook sees a script before shfmt rewrites it; two scripts
# passed shellcheck as committed and failed it (SC2016) once formatted.
# Requiring a run that changes nothing closes both: when no fixer rewrites
# anything, every check saw the committed bytes.
#
# HOW
# ---
# The hooks run in a disposable detached worktree of HEAD. The caller's
# working tree, index and stash are never touched, and uncommitted edits cannot
# make the test pass or fail. The worktree is made directly in the workspace
# root, beside the checkout, where AGENTS.md puts every checkout of this repo
# ("Where a checkout -- or a worktree -- has to live"), and removed on exit.
#
# First a POSITIVE CONTROL: a file planted with a trailing space must fail the
# same configuration and be rewritten by it. Without it, an empty or wrong
# configuration would pass the whole-tree run with nothing checked. Then the
# whole-tree run, which must (1) exit 0 and (2) leave every tracked file as
# HEAD has it.
#
# THE TWO CARGO BUILD HOOKS ARE NOT RUN. clippy and cargo-check compile
# src/db-backend, whose path dependencies include git submodules under libs/
# and the sibling checkout ../codetracer-trace-format. A fresh worktree has
# neither, so in it they could only fail. Neither takes a file list
# (pass_filenames = false): a commit that stages any .rs file runs both over
# the whole crate, as --all-files would. The crate's lint state is lint-rust's
# (ci/lint/rust.sh), which records that db-backend's clippy is not clean yet.
# rustfmt does run; it needs neither.
#
# INPUTS
# ------
#   CT_PRE_COMMIT_CONFIG  the configuration git-hooks.nix generated from
#                         nix/pre-commit.nix. Default: the checkout's
#                         .pre-commit-config.yaml, which devShells.default
#                         links to it each time the shell is entered.
#   SKIP                  pre-commit's own list of hook ids not to run, added
#                         to clippy and cargo-check. The result names every
#                         skipped hook, so a green run never reads as covering
#                         a hook it did not run.
#
# pre-commit and the hooks' tools come from PATH, as devShells.default and
# devShells.pre-commit provide them. Exit status: 0 green, 1 a finding or a
# rewrite, 2 no configuration, 3 a missing tool or a failed positive control.
#
# Lane: ci/lint/nix.sh (lint-nix).
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
me="pre-commit-all-files"

fail() {
	echo "${me}: FAIL: $*" >&2
	exit 1
}

for tool in git pre-commit; do
	command -v "${tool}" >/dev/null 2>&1 || {
		echo "${me}: ${tool} is not on PATH; run inside nix develop (devShells.default or .#pre-commit) (exit 3)" >&2
		exit 3
	}
done

config="${CT_PRE_COMMIT_CONFIG:-${repo}/.pre-commit-config.yaml}"
[ -f "${config}" ] || {
	echo "${me}: no hook configuration at ${config}" >&2
	echo "${me}: enter devShells.default (it links .pre-commit-config.yaml), or set CT_PRE_COMMIT_CONFIG to the configuration git-hooks.nix generated (exit 2)" >&2
	exit 2
}
# The link points into /nix/store. Resolved, the path lies outside the
# worktree, so pre-commit does not ask for it to be staged there.
config="$(readlink -f "${config}")"

# The cargo build hooks never run here (see the head of this file); the
# caller's own SKIP adds to them.
export SKIP="clippy,cargo-check${SKIP:+,${SKIP}}"

scratch="$(mktemp -d "${TMPDIR:-/tmp}/ct-${me}.XXXXXX")"
workspace="$(dirname "${repo}")"
tree="$(mktemp -d "${workspace}/.$(basename "${repo}")-all-files.XXXXXX")" || {
	echo "${me}: cannot create the disposable worktree in ${workspace} (exit 3)" >&2
	exit 3
}
cleanup() {
	git -C "${repo}" worktree remove --force "${tree}" >/dev/null 2>&1 || rm -rf "${tree:?}"
	git -C "${repo}" worktree prune >/dev/null 2>&1 || true
	rm -rf "${scratch:?}"
}
trap cleanup EXIT

head="$(git -C "${repo}" rev-parse HEAD)"
git -C "${repo}" worktree add --quiet --detach "${tree}" "${head}"

# run_hooks LOG ARGS...: pre-commit in the disposable worktree. Its own cache
# goes to the scratch directory, not the caller's ~/.cache/pre-commit.
run_hooks() {
	local log="$1"
	shift
	(cd "${tree}" && PRE_COMMIT_HOME="${scratch}/pre-commit-home" \
		pre-commit run --hook-stage pre-commit --color never --config "${config}" "$@") >"${log}" 2>&1
}

# --- positive control -------------------------------------------------------
# Unset SKIP: the control is about the configuration, not about this run's
# choice of hooks.
control="ct-all-files-positive-control.txt"
printf 'a planted trailing space \n' >"${tree}/${control}"
if (unset SKIP && run_hooks "${scratch}/control.log" --files "${control}"); then
	cat "${scratch}/control.log" >&2
	echo "${me}: positive control: ${config} passed a file with a trailing space, so it is not the configuration nix/pre-commit.nix declares (exit 3)" >&2
	exit 3
fi
[ "$(cat "${tree}/${control}")" = 'a planted trailing space' ] || {
	cat "${scratch}/control.log" >&2
	echo "${me}: positive control: the fixer hooks did not rewrite the planted file (exit 3)" >&2
	exit 3
}
rm -f "${tree}/${control}"
echo "  ok   positive control: the configuration fails and rewrites a planted trailing space"

# --- the whole-tree run -----------------------------------------------------
status=0
run_hooks "${scratch}/run.log" --all-files --show-diff-on-failure || status=$?
cat "${scratch}/run.log"
echo "${me}: NOT RUN (SKIP): ${SKIP}"

rewritten="$(git -C "${tree}" status --porcelain --untracked-files=no)"
if [ "${status}" -ne 0 ] || [ -n "${rewritten}" ]; then
	{
		echo "${me}: the whole-tree run of the hooks is red at ${head} (pre-commit exit ${status})"
		sed -n "s/^\(.*[^.]\)\.\{3,\}Failed\$/${me}: failed hook: \1/p" "${scratch}/run.log"
		while IFS= read -r line; do
			[ -z "${line}" ] || echo "${me}: rewritten by a fixer hook: ${line}"
		done <<<"${rewritten}"
	} >&2
	fail "commit the fixers' output and fix each finding above; see the head of ${BASH_SOURCE[0]}"
fi
echo "  ok   every hook passes over all files at ${head}, and no fixer rewrites a committed file"
