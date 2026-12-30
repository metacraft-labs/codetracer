#!/usr/bin/env bash
# flake-lock-revision.sh <input> [<flake.lock>] -- print the revision the lock
# holds for a root input of the flake (default: the flake.lock of this
# checkout).
#
# For a workflow step that runs before the dev shell: bash builtins only,
# because a darwin runner has no sed or jq there, and nothing newer than the
# bash 3.2 of macOS. It reads the lock as Nix writes it, two spaces a level.
#
# The input is looked up in the root node first. A second flake that brings the
# same input gives the lock two nodes, `<input>` and `<input>_2`, and either
# can be ours. An input that follows another one has no revision of its own and
# is refused.
set -euo pipefail

input="${1:?usage: flake-lock-revision.sh <input> [<flake.lock>]}"
case "${BASH_SOURCE[0]}" in
*/*) here="${BASH_SOURCE[0]%/*}" ;;
*) here=. ;;
esac
lock="${2:-$here/../../flake.lock}"

die() {
	echo "::error::flake-lock-revision.sh: $*" >&2
	exit 1
}
[ -r "$lock" ] || die "cannot read '$lock'"
# The name goes into a regular expression below.
case "$input" in
*[!A-Za-z0-9_-]*) die "'$input' is not the name of an input" ;;
esac

# $1 = a node, $2 = a regular expression with one group: print the group of the
# first line of that node that matches.
in_node() {
	local line inside=0
	while IFS= read -r line; do
		if [ "$line" = "    \"$1\": {" ]; then
			inside=1
		elif [ "$line" = "    }," ] || [ "$line" = "    }" ]; then
			inside=0
		elif [ "$inside" = 1 ] && [[ $line =~ $2 ]]; then
			printf '%s\n' "${BASH_REMATCH[1]}"
			return 0
		fi
	done <"$lock"
	return 1
}

node="$(in_node root "^        \"$input\": \"([^\"]+)\",?\$")" ||
	die "the root of '$lock' has no input '$input' with a node of its own"
in_node "$node" '^        "rev": "([0-9a-f]{40})",?$' ||
	die "'$lock' locks no 40-hex revision for '$input' (node '$node')"
