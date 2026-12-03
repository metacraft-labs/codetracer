#!/usr/bin/env bash
# provision-needle-siblings.sh -- clone the sibling repositories the mutation
# controls' arms point into, beside this checkout, at their pinned revisions,
# so ci/test/mutation-control-drift.sh's Step 7 (the needle scan) can assess
# every stale control instead of reporting it NOT ASSESSED.
#
# Usage: GH_TOKEN=<token> bash ci/test/provision-needle-siblings.sh
#
# THE SET is derived from the control files, not listed here: every entry
# whose first path component is not tracked in this repository names a
# sibling, either `<repo>/...`, `../<repo>/...` or `<alias>:<path>`. A new
# sibling-hosted control is then covered without editing this script. The one
# alias, `specs:`, is the specification checkout ../codetracer-pm, which is how
# run-plat68-keymaps-mutations.py resolves it.
#
# THE PIN for each repository comes from ci/test/siblings/repro.lock, else
# repro.lock, the same revision the harness is graded against. Both locks list
# one dependency per line. A repository that neither lock pins is refused by
# name, because cloning a tip would assess code nobody pinned.
#
# Each repository is cloned to ../<repo>, the harnesses' default
# (`ROOT.parent / <repo>`), with a depth-1 fetch of the pinned commit.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$root"
: "${GH_TOKEN:?GH_TOKEN must be set (the CI installation token)}"

declare -A alias=([specs]=codetracer-pm)

repos="$(git ls-files '*-mutation-control.sha256' | xargs grep -hvE '^#|^[[:space:]]*$' |
	awk '{print $2}' | sed 's|#.*||' | while IFS= read -r p; do
		first="${p%%/*}"
		[ "$first" = ".." ] && { rest="${p#../}"; first="${rest%%/*}"; }
		case "$first" in *:*) first="${first%%:*}" ;; esac
		[ -n "${alias[$first]:-}" ] && first="${alias[$first]}"
		# Tracked here: not a sibling.
		git ls-files --error-unmatch -- "${p%%#*}" >/dev/null 2>&1 && continue
		[ -e "$first" ] && continue
		printf '%s\n' "$first"
	done | sort -u)"
[ -n "$repos" ] || { echo "provision-needle-siblings: no sibling-hosted control entries found" >&2; exit 1; }

pin_of() { # <repo>: its revision in the test lock, else repro.lock
	local r="$1" lock rev
	for lock in ci/test/siblings/repro.lock repro.lock; do
		rev="$(grep -oE "name = \"$r\"[^}]*revision = \"[0-9a-f]{40}\"" "$lock" 2>/dev/null |
			grep -oE '[0-9a-f]{40}' | head -1 || true)"
		[ -n "$rev" ] && { printf '%s' "$rev"; return 0; }
	done
	return 1
}

fails=0
for r in $repos; do
	if ! rev="$(pin_of "$r")"; then
		echo "::error::provision-needle-siblings: $r is named by a mutation control but pinned by neither ci/test/siblings/repro.lock nor repro.lock"
		fails=1
		continue
	fi
	dest="$root/../$r"
	if [ -d "$dest/.git" ] && [ "$(git -C "$dest" rev-parse HEAD 2>/dev/null)" = "$rev" ]; then
		echo "$r: already at $rev"
		continue
	fi
	# Never deletes: an existing checkout is moved to the pin, and anything at
	# ../<repo> that is not a git checkout is refused.
	if [ -e "$dest" ] && [ ! -d "$dest/.git" ]; then
		echo "::error::provision-needle-siblings: ../$r exists and is not a git checkout; not touching it"
		fails=1
		continue
	fi
	[ -d "$dest/.git" ] || git init -q "$dest"
	git -C "$dest" fetch -q --depth 1 "https://x-access-token:${GH_TOKEN}@github.com/metacraft-labs/$r" "$rev"
	git -C "$dest" checkout -q --detach FETCH_HEAD
	echo "$r: $rev -> ../$r"
done
exit "$fails"
