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
#
# THE RECIPES' OWN PINS. When reprobuild compiles another repository's recipe
# (`repro exec ../codetracer-wasm-recorder`), it judges the siblings by THAT
# repository's lock. So the same is done for the lock of every checkout under
# <siblings-root> that has a `repro.nim`, for the siblings a recipe compile
# reads (recipe_siblings below). What cannot be shown there is a warning: this
# job need not load that recipe, and reprobuild refuses the sibling itself if
# it does.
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

# The siblings reprobuild compiles into a recipe, and so judges: the names in its
# `bootstrapSiblingPackagePathFlagsFor` and `config.nims`.
recipe_siblings=" io-mon nim-stackable-hooks gosti runquota nim-shm-queue nim-shm-gset
 nim-cli-spec nim-entrypoints nim-confutils nim-exec-protocols
 reprobuild-test-adapters nim-bearssl nimcrypto nim-stew nim-faststreams
 nim-serialization nim-json-serialization nim-toml-serialization
 nim-ssz-serialization "
recipe_siblings="${recipe_siblings//$'\n'/ }"

# Prints "NAME URL REVISION" for each vcs dependency of LOCK, whatever other
# fields its entry has. The lock's record of its own repository is no pin.
lock_pins() { # lock_pins LOCK
	# The patterns are variables: bash 3.2, macOS's, reads quotes and regular
	# expressions written in place differently.
	local rest table name url rev
	local opening='{ name = "'
	local rev_field='[ ,]revision = "([0-9a-f]{40})"' url_field='[ ,]url = "([^"]+)"'
	rest="$(<"$1")"
	while [[ $rest == *"$opening"* ]]; do
		rest="${rest#*"$opening"}"
		name="${rest%%\"*}"
		table="${rest%%\}*}"
		[[ $table == *'coord_kind = "vcs"'* && $table != *'self = "true"'* ]] || continue
		[[ $table =~ $rev_field ]] || continue
		rev="${BASH_REMATCH[1]}"
		[[ $table =~ $url_field ]] || continue
		url="${BASH_REMATCH[1]}"
		printf '%s %s %s\n' "$name" "$url" "$rev"
	done
}

# A fetch that stands still, below 1000 bytes a second for two minutes, is given
# up.
fetch() { # fetch DIR ARGUMENT...
	local dir="$1"
	shift
	git -C "$dir" -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=120 fetch --quiet "$@"
}

# Makes PIN reachable from the HEAD of DIR if fetching can; sets `head`.
make_reachable() { # make_reachable DIR NAME URL PIN PINNER
	head="$(git -C "$1" rev-parse HEAD)"
	if [ "$(git -C "$1" rev-parse --is-shallow-repository)" = true ]; then
		echo "reprobuild-pinned-siblings: $2 is a shallow checkout at ${head:0:12}; $5 pins ${4:0:12}; fetching its full history" >&2
		fetch "$1" --unshallow origin ||
			fetch "$1" --unshallow "$3" || true
	fi
	if ! reachable "$1" "$4" && ! git -C "$1" cat-file -e "$4^{commit}" 2>/dev/null; then
		echo "reprobuild-pinned-siblings: $2 lacks ${4:0:12}, which $5 pins; fetching it" >&2
		fetch "$1" origin "$4" ||
			fetch "$1" "$3" "$4" || true
	fi
	reachable "$1" "$4"
}

# Only a repository of its own, not a directory inside another checkout.
own_checkout() { # own_checkout DIR
	git -C "$1" rev-parse --git-dir >/dev/null 2>&1 &&
		[ "$(git -C "$1" rev-parse --show-toplevel 2>/dev/null)" = "$(cd "$1" && pwd -P)" ]
}

checked=0
repaired=0
failed=0
head=
pins="$(lock_pins "$lock")"
while read -r name url pin; do
	dir="$root/$name"
	if [ -z "$name" ] || [ "$name" = reprobuild ] || ! own_checkout "$dir"; then
		continue
	fi
	checked=$((checked + 1))
	if reachable "$dir" "$pin"; then
		continue
	fi
	if make_reachable "$dir" "$name" "$url" "$pin" reprobuild; then
		echo "reprobuild-pinned-siblings: $name at ${head:0:12} is now shown to be at or ahead of reprobuild's pin ${pin:0:12}" >&2
		repaired=$((repaired + 1))
	else
		echo "::error::reprobuild-pinned-siblings: $dir is at ${head:0:12}, which is not at or ahead of ${pin:0:12}, the revision $rb pins for it. reprobuild refuses to compile against it. Move $name in codetracer's repro.lock to a revision at or after ${pin:0:12}, or move the reprobuild pin." >&2
		failed=$((failed + 1))
	fi
done <<<"$pins"
echo "reprobuild-pinned-siblings: $checked sibling(s) checked against $lock, $repaired made reachable, $failed behind" >&2

repaired=0
unshown=" "
for recipe in "$root"/*/repro.nim; do
	recipe="${recipe%/repro.nim}"
	if [ ! -f "$recipe/repro.lock" ] || [ "$recipe" = "$rb" ]; then
		continue
	fi
	pinner="${recipe##*/}"
	pins="$(lock_pins "$recipe/repro.lock")"
	while read -r name url pin; do
		dir="$root/$name"
		if [ -z "$name" ] || [[ $recipe_siblings != *" $name "* ]] || [ "$dir" = "$recipe" ] ||
			[[ $unshown == *" $name=$pin "* ]] || ! own_checkout "$dir"; then
			continue
		fi
		if reachable "$dir" "$pin"; then
			continue
		fi
		if make_reachable "$dir" "$name" "$url" "$pin" "$pinner"; then
			echo "reprobuild-pinned-siblings: $name at ${head:0:12} now shows ${pin:0:12}, which $pinner pins" >&2
			repaired=$((repaired + 1))
		else
			echo "::warning::reprobuild-pinned-siblings: $pinner pins $name at ${pin:0:12}, and the checkout at ${head:0:12} is not at or ahead of it. reprobuild would refuse it for that recipe." >&2
			unshown="$unshown$name=$pin "
		fi
	done <<<"$pins"
done
echo "reprobuild-pinned-siblings: $repaired revision(s) that other recipes pin made reachable" >&2
[ "$failed" = 0 ]
