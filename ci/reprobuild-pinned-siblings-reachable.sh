#!/usr/bin/env bash
# Make every sibling checkout prove that it is at or ahead of the revision the
# pinned reprobuild checkout pins for it.
#
#   ci/reprobuild-pinned-siblings-reachable.sh <siblings-root> [<reprobuild-checkout>]
#
# WHY. codetracer's `repro.lock` pins reprobuild, and reprobuild's own
# `repro.lock` pins the siblings reprobuild itself compiles against
# (nim-stackable-hooks, nim-shm-queue, io-mon, ...). Many of them are also in
# codetracer's lock, usually at a later revision. When the build compiles
# reprobuild's interface, reprobuild's sibling-source check accepts a sibling
# checkout only when `git merge-base --is-ancestor <its pin> HEAD` succeeds in
# that checkout (repro_core/sibling_source_policy). In a SHALLOW checkout
# that test fails even when the sibling is ahead of the pin, because the pin
# is not in the local history at all.
#
# That is what failed zgui.yml run 46139386810 (codetracer 68b4e4f1cbe) on
# the persistent runner gpu-server-002-mcl-004:
#
#   no acceptable source for STACKABLE_HOOKS_SRC (stackable_hooks.nim):
#   .../reprobuild pins 'nim-stackable-hooks' at c34e3252d413..., but the
#   sibling is at 07319306758c, which is not at or ahead of the revision ...
#
# Upstream, 0731930 IS a descendant of c34e325. The runner's
# `nim-stackable-hooks` and `nim-shm-queue` checkouts, made by an earlier job
# and adopted by `repro develop`, were depth-1 clones
# (`git rev-parse --is-shallow-repository` -> true; c34e325 absent). An
# ephemeral runner clones afresh and never meets this.
#
# WHAT IT DOES. For each `vcs` dependency of the reprobuild checkout's lock
# whose checkout exists under <siblings-root>:
#
#   * pin reachable from HEAD           -> nothing to do;
#   * not reachable, checkout shallow   -> `git fetch --unshallow` and test again;
#   * not reachable, pin object absent  -> `git fetch origin <pin>` and test again;
#   * still not reachable               -> fail, naming both revisions: the
#     sibling really is behind (or off the line of) reprobuild's pin, and no
#     fetch can fix that; codetracer's lock has to move.
#
# It never moves a checkout's HEAD: codetracer's own lock decides that, and
# `repro develop` has already applied it. Absent siblings are left alone:
# reprobuild then takes the pinned tree the development shell exports.
set -euo pipefail

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
	echo "usage: $0 <siblings-root> [<reprobuild-checkout>]" >&2
	exit 2
fi
root="$(cd "$1" && pwd -P)"
rb="${2:-$root/reprobuild}"
lock="$rb/repro.lock"
if [ ! -f "$lock" ]; then
	echo "reprobuild-pinned-siblings: no reprobuild lock at $lock; nothing to check" >&2
	exit 0
fi

reachable() { # reachable DIR PIN
	git -C "$1" merge-base --is-ancestor "$2" HEAD >/dev/null 2>&1
}

entry='\{ name = "([^"]+)", coord_kind = "vcs", url = "([^"]+)", revision = "([0-9a-f]{40})"'
rest="$(<"$lock")"
checked=0
repaired=0
failed=0
while [[ $rest =~ $entry ]]; do
	name="${BASH_REMATCH[1]}"
	url="${BASH_REMATCH[2]}"
	pin="${BASH_REMATCH[3]}"
	rest="${rest#*"${BASH_REMATCH[0]}"}"
	dir="$root/$name"
	[ "$name" != reprobuild ] || continue
	git -C "$dir" rev-parse --git-dir >/dev/null 2>&1 || continue
	# Only a repository of its own, not a directory inside another checkout.
	[ "$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null)" = "$(cd "$dir" && pwd -P)" ] || continue
	checked=$((checked + 1))
	if reachable "$dir" "$pin"; then
		continue
	fi
	head="$(git -C "$dir" rev-parse HEAD)"
	if [ "$(git -C "$dir" rev-parse --is-shallow-repository)" = true ]; then
		echo "reprobuild-pinned-siblings: $name is a shallow checkout at ${head:0:12}; reprobuild pins ${pin:0:12}; fetching its full history" >&2
		git -C "$dir" fetch --quiet --unshallow origin ||
			git -C "$dir" fetch --quiet --unshallow "$url" || true
	fi
	if ! reachable "$dir" "$pin" && ! git -C "$dir" cat-file -e "$pin^{commit}" 2>/dev/null; then
		echo "reprobuild-pinned-siblings: $name lacks reprobuild's pin ${pin:0:12}; fetching it" >&2
		git -C "$dir" fetch --quiet origin "$pin" ||
			git -C "$dir" fetch --quiet "$url" "$pin" || true
	fi
	if reachable "$dir" "$pin"; then
		echo "reprobuild-pinned-siblings: $name at ${head:0:12} is now shown to be at or ahead of reprobuild's pin ${pin:0:12}" >&2
		repaired=$((repaired + 1))
	else
		echo "::error::reprobuild-pinned-siblings: $dir is at ${head:0:12}, which is not at or ahead of ${pin:0:12}, the revision $rb pins for it. reprobuild refuses to compile against it. Move $name in codetracer's repro.lock to a revision at or after ${pin:0:12}, or move the reprobuild pin." >&2
		failed=$((failed + 1))
	fi
done
echo "reprobuild-pinned-siblings: $checked sibling(s) checked against $lock, $repaired made reachable, $failed behind" >&2
[ "$failed" = 0 ]
