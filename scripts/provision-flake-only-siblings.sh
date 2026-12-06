#!/usr/bin/env bash
# =============================================================================
# provision-flake-only-siblings.sh — clone the siblings whose ONLY lock is
# flake.lock, at the revision flake.lock locks, when they are missing.
#
# Most siblings a build reads are pinned by `repro.lock`, and `repro ws enable
# codetracer` (or CI's provision-repro-lock-siblings) brings them in at their
# locked revision. A few cannot be: codetracer-native-recorder,
# codetracer-native-backend and codetracer-visual-replay are private, and
# `repro.lock` is public, so repro.nim's develop-set `uses` cannot name them
# (the paragraph above its `"isonim-gpui >=0"` entry) and
# ci/test/sibling-provisioning-test.sh's UNLOCKED_SIBLINGS fails if the lock
# ever pins one. flake.lock is their lock. CI clones them at its revisions
# through `scripts/sibling-pins.sh` (setup-db-backend-siblings and the
# workflows' `<name>=<sha>` entries); this is the same thing for a local
# build, so a workspace that lacks one does not stop at
# scripts/require-siblings.sh with a remedy that clones `dev`.
#
# The set is derived, not listed: every sibling `sibling-pins.sh --all`
# resolves that `repro.lock` has no entry for. A sibling repro.lock pins is the
# workspace's to provision, and is left alone here.
#
# A sibling that is already present is NEVER touched -- it may be the
# developer's own checkout with work in it. Only a missing directory is
# cloned, and the clone is left detached at the flake.lock revision.
#
# Credentials are the caller's own, tried in order: gh's login when `gh auth
# status` says it is logged in (gh as the credential helper for that one
# command; no git config is written), then the org's ssh URL, then a plain
# https clone through git's configured credential helper. Nothing prompts:
# GIT_TERMINAL_PROMPT=0, and ssh runs in batch mode.
#
#   CODETRACER_SIBLING_REMOTE_ORG  clone base (default https://github.com/metacraft-labs),
#                                  the variable require-siblings.sh's remedy uses
#   CODETRACER_SKIP_SIBLING_PROVISION=1  do nothing (an offline build that wants
#                                  require-siblings.sh's report instead)
#
# Usage: provision-flake-only-siblings.sh [<codetracer checkout>]
# Contract test: ci/test/provision-flake-only-siblings-test.sh
# =============================================================================
set -euo pipefail

repo_root="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
workspace_root="$(cd "$repo_root/.." && pwd)"
remote_org="${CODETRACER_SIBLING_REMOTE_ORG:-https://github.com/metacraft-labs}"

[ "${CODETRACER_SKIP_SIBLING_PROVISION:-}" = 1 ] && exit 0
# A stripped-down tree (the build-once contract fixtures) has no pins to read.
[ -f "$repo_root/flake.lock" ] && [ -f "$repo_root/scripts/sibling-pins.sh" ] || exit 0

pins="$("${BASH:-bash}" "$repo_root/scripts/sibling-pins.sh" --all)" || {
	printf 'provision-flake-only-siblings: sibling-pins.sh could not resolve flake.lock\n' >&2
	exit 1
}

# The org as an ssh URL base: https://HOST/PATH -> git@HOST:PATH. Empty when the
# remote is not an https URL (a local directory in the contract test), where
# ssh does not apply.
ssh_org=""
case "$remote_org" in
https://*/*)
	_hp="${remote_org#https://}"
	ssh_org="git@${_hp%%/*}:${_hp#*/}"
	;;
esac
gh_logged_in=0
command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1 && gh_logged_in=1

# try_clone <label> <url> <git -c args...>: clone into $tmp and check the pinned
# revision out detached, using the same credentials for the follow-up fetch.
# Leaves nothing behind on failure, and appends what happened to $tried.
try_clone() {
	local label="$1" url="$2" err
	shift 2
	rm -rf "$tmp"
	if err="$(GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND="${GIT_SSH_COMMAND:-ssh -o BatchMode=yes}" \
		git "$@" clone --quiet --no-checkout "$url" "$tmp" 2>&1)" &&
		{ git -C "$tmp" cat-file -e "$rev^{commit}" 2>/dev/null ||
			err="$(GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND="${GIT_SSH_COMMAND:-ssh -o BatchMode=yes}" \
				git "$@" -C "$tmp" fetch --quiet origin "$rev" 2>&1)"; } &&
		err="$(git -C "$tmp" checkout --quiet --detach "$rev" 2>&1)"; then
		return 0
	fi
	rm -rf "$tmp"
	tried+="    $label ($url): $(printf '%s' "$err" | tail -n 1)"$'\n'
	return 1
}

while IFS='=' read -r name rev; do
	[ -n "$name" ] || continue
	grep -q "name = \"$name\"," "$repo_root/repro.lock" 2>/dev/null && continue
	dest="$workspace_root/$name"
	[ -e "$dest" ] && continue
	printf 'provision-flake-only-siblings: cloning %s at %s (flake.lock)\n' "$name" "$rev" >&2
	tmp="$dest.provisioning.$$"
	tried=""
	# In the order the caller's environment most likely authenticates: gh's own
	# login (as the credential helper for this command only; no git config is
	# changed), then an ssh key, then whatever credential helper git already has.
	if { [ "$gh_logged_in" = 1 ] &&
		try_clone "https with gh's credentials" "$remote_org/$name" \
			-c credential.helper= -c "credential.https://github.com.helper=!gh auth git-credential"; } ||
		{ [ -n "$ssh_org" ] && try_clone ssh "$ssh_org/$name.git"; } ||
		try_clone "https with git's own credential helper" "$remote_org/$name"; then
		mv "$tmp" "$dest"
		continue
	fi
	[ "$gh_logged_in" = 1 ] || tried="    https with gh's credentials: skipped, gh is not logged in"$'\n'"$tried"
	{
		printf 'provision-flake-only-siblings: could not clone %s at %s (the revision flake.lock locks).\n' "$name" "$rev"
		printf '  It is a private repository, so the clone needs credentials. Tried:\n%s' "$tried"
		# shellcheck disable=SC2016 # literal backquotes around a command to type
		printf '  Fix: run `gh auth login`, or add an ssh key for github.com, then re-run the build.\n'
		printf '  Or clone it yourself: git clone %s/%s %s && git -C %s checkout --detach %s\n' "$remote_org" "$name" "$dest" "$dest" "$rev"
	} >&2
	exit 1
done <<<"$pins"
