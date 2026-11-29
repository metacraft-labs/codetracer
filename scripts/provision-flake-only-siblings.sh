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
# Credentials are git's own: the clone runs with the caller's HOME and git
# configuration, so whatever lets `git clone` reach a private metacraft-labs
# repository (a credential helper, `gh auth setup-git`, an SSH insteadOf)
# applies unchanged.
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

while IFS='=' read -r name rev; do
	[ -n "$name" ] || continue
	grep -q "name = \"$name\"," "$repo_root/repro.lock" 2>/dev/null && continue
	dest="$workspace_root/$name"
	[ -e "$dest" ] && continue
	printf 'provision-flake-only-siblings: cloning %s at %s (flake.lock)\n' "$name" "$rev" >&2
	tmp="$dest.provisioning.$$"
	rm -rf "$tmp"
	if ! git clone --quiet --no-checkout "$remote_org/$name" "$tmp" ||
		! { git -C "$tmp" cat-file -e "$rev^{commit}" 2>/dev/null ||
			git -C "$tmp" fetch --quiet origin "$rev"; } ||
		! git -C "$tmp" checkout --quiet --detach "$rev"; then
		rm -rf "$tmp"
		printf 'provision-flake-only-siblings: could not clone %s/%s at %s.\n' "$remote_org" "$name" "$rev" >&2
		printf '  It is private: git needs credentials for it (gh auth setup-git, or an SSH insteadOf).\n' >&2
		exit 1
	fi
	mv "$tmp" "$dest"
done <<<"$pins"
