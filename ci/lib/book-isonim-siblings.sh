#!/usr/bin/env bash
# book-isonim-siblings.sh [--replace] [--print] <repo-root> [<into>]
#
# Put the repositories docs/book-isonim compiles against beside the codetracer
# checkout (<into>, default <repo-root>/..), each at the revision THIS commit
# pins:
#
#   isonim, isonim-tui, nim-everywhere,
#   nim-faststreams, nim-stew                           repro.lock
#   codetracer-design-system                            the submodule's revision
#   isonim-docs                                         docs/book-isonim/shell/flake.lock
#
# WHY PINS. The publishing job used to clone the tip of every default branch.
# A framework that began to need a module its sibling's default branch did not
# have yet stopped the site from being published for weeks, with no change in
# this repository. With pins the same commit builds the same book.
#
# A pull request that moves only a pin does not start the book's job (its
# `docs-scope` looks at docs/ and the deploy scripts), so run
# `just test-book-isonim` by hand when repro.lock moves isonim.
#
# All seven are public, so they are fetched without a credential.
#
# --print    list "<name> <revision>" and fetch nothing.
# --replace  delete whatever is at a sibling's place and fetch it again, also
#            when it looks right: `git status` does not show ignored files, and
#            a build would use what an earlier job left there. For CI, whose
#            runner keeps the last job's checkouts. Without it a checkout that
#            is not clean and at its pin is refused, so nobody's work is lost.
set -euo pipefail

die() {
	echo "book-isonim-siblings.sh: ERROR -- $*" >&2
	exit 1
}

replace=0
print=0
while [ $# -gt 0 ]; do
	case "$1" in
	--replace) replace=1 ;;
	--print) print=1 ;;
	-*) die "unknown option '$1'" ;;
	*) break ;;
	esac
	shift
done
repo_root="$(cd "${1:?usage: book-isonim-siblings.sh [--replace] [--print] <repo-root> [<into>]}" && pwd)"
into="$(cd "${2:-$repo_root/..}" && pwd)"

lock_revision() {
	# One dependency per line: { name = "isonim", ..., revision = "<40 hex>", ... }
	sed -n "s/^  { name = \"$1\", .*revision = \"\([0-9a-f]\{40\}\)\".*/\1/p" "$repo_root/repro.lock"
}

pins=""
pin() {
	[[ $2 =~ ^[0-9a-f]{40}$ ]] || die "found no single pinned revision of '$1' in $3"
	pins+="$1 $2"$'\n'
}
for name in isonim isonim-tui nim-everywhere nim-faststreams nim-stew; do
	pin "$name" "$(lock_revision "$name")" repro.lock
done
pin codetracer-design-system \
	"$(git -C "$repo_root" rev-parse --verify -q HEAD:libs/codetracer-design-system || true)" \
	"the submodule libs/codetracer-design-system"
pin isonim-docs \
	"$(jq -r '.nodes["isonim-docs"].locked.rev // empty' "$repo_root/docs/book-isonim/shell/flake.lock")" \
	docs/book-isonim/shell/flake.lock

if [ "$print" = 1 ]; then
	printf '%s' "$pins"
	exit 0
fi

fetch() {
	# Anonymous requests are refused now and then; try again before failing.
	local attempt
	for attempt in 1 2 3; do
		git -C "$1" fetch -q --depth 1 origin "$2" && return 0
		[ "$attempt" = 3 ] || sleep $((attempt * 5))
	done
	return 1
}

while read -r name revision; do
	[ -n "$name" ] || continue
	dest="$into/$name"
	# Fetched beside its place and then moved, so a failure leaves no half-made
	# checkout behind that a later run would refuse.
	part="$into/.$name.book-isonim-part"
	if [ "$replace" = 1 ]; then
		rm -rf "$dest"
	elif [ -e "$dest" ] || [ -L "$dest" ]; then
		if [ "$(git -C "$dest" rev-parse --show-toplevel 2>/dev/null)" = "$(cd "$dest" 2>/dev/null && pwd -P)" ] &&
			[ "$(git -C "$dest" rev-parse HEAD)" = "$revision" ] &&
			[ -z "$(git -C "$dest" status --porcelain)" ]; then
			echo "$name: already at $revision"
			continue
		fi
		die "'$dest' is not a clean checkout of $revision; move it away, or pass --replace to overwrite it"
	fi
	rm -rf "$part"
	git init -q "$part"
	git -C "$part" remote add origin "https://github.com/metacraft-labs/$name.git"
	fetch "$part" "$revision" || die "could not fetch $name at $revision"
	git -C "$part" checkout -q --detach FETCH_HEAD
	mv "$part" "$dest"
	echo "$name: $revision"
done <<<"$pins"
