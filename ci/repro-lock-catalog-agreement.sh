#!/usr/bin/env bash
# repro-lock-catalog-agreement.sh — every lock in repro.lock's closure pins the
# same reprobuild-packages catalog as repro.lock itself.
#
#   ci/repro-lock-catalog-agreement.sh [<root repro.lock>] [<siblings root>]
#
# reprobuild compiles a solve's recipes against ONE package catalog, and it
# refuses a compile that would resolve catalog interfaces from two ("this
# compile would resolve reprobuild-packages interfaces from two catalogs"). So
# a sibling whose own repro.lock pins another reprobuild-packages revision than
# the root breaks every refresh of the root, and every platform re-solve. It
# did: the root pinned 2c58192a while runquota's lock pinned 15ceea67, and the
# arm64-macosx re-solve died on it.
#
# Reads <siblings root>/<name>/repro.lock for each member of the root entry's
# `depends` that is checked out there; a member that is not checked out is
# skipped (its absence is another check's business). Exits 1 naming every
# sibling whose catalog differs. bash builtins only, like the build-input
# selector, apart from one `nix eval` per pinned tree it was not told about.
set -euo pipefail

root_lock="${1:-repro.lock}"
siblings_root="${2:-..}"
[ -f "$root_lock" ] || {
	echo "repro-lock-catalog-agreement: no lock at $root_lock" >&2
	exit 2
}

catalog_rev() { # $1 = lock path -> the reprobuild-packages revision it pins, or ''
	local text
	text="$(<"$1")"
	local entry='name = "reprobuild-packages", coord_kind = "vcs", url = "[^"]*", revision = "([0-9a-f]{40})"'
	if [[ $text =~ $entry ]]; then
		echo "${BASH_REMATCH[1]}"
	fi
}

root_text="$(<"$root_lock")"
root_node='(self = "true"|path = "\.")[^}]*depends = "([^"]*)"'
[[ $root_text =~ $root_node ]] || {
	echo "repro-lock-catalog-agreement: $root_lock declares no develop set" >&2
	exit 2
}
IFS=',' read -r -a members <<<"${BASH_REMATCH[2]}"
want="$(catalog_rev "$root_lock")"
if [ -z "$want" ]; then
	echo "repro-lock-catalog-agreement: $root_lock pins no reprobuild-packages; nothing to agree with"
	exit 0
fi

# Which names a sibling's recipe resolves FROM THE CATALOG, classified the
# way reprobuild resolves a `uses:` name (repro_project_dsl `usesImportCode`):
#
#   1. a bundled stdlib selector (`BundledStdlibSelectors`) imports the
#      stdlib's own module, and the catalog is never consulted for it, even
#      when the catalog defines the same name (`gcc`);
#   2. else a workspace producer, `<siblings root>/<name>/repro.nim`, is
#      imported;
#   3. only then is the catalog's `packages/interfaces/<name>/` consulted.
#
# A name the pinned reprobuild stdlib also defines
# (repro_dsl_stdlib/packages/<name>.nim) is NOT counted as catalog use: it
# resolves from the stdlib standalone (io-mon's `patchelf`, registered through
# the bundled `readelf`) and from the catalog only inside a solve that selects
# one, and `repro lock refresh` records no catalog for it. Which source should
# win is open in reprobuild-pm (issue 2026-12-03 "a name both the stdlib and
# the catalog define resolves from a different source standalone and inside a
# solve with a catalog"); change `stdlib_defines` below if it decides the
# catalog wins.
#
# A sibling whose recipe names a catalog-only package while its lock pins no
# catalog resolves it from an unpinned checkout, and reprobuild counts that as
# a second catalog (io-mon's `patchelf`, against the root's pinned one).
#
# Both lists come from the PINNED trees, never from whatever happens to be
# cloned: the catalog is the flake's `reprobuild-packages` input (the dev
# shell exports it as REPROBUILD_PACKAGES_ROOT), and the bundled list is read
# from the flake's `reprobuild` input. CI clones neither beside the siblings,
# and reading them from there checked nothing in CI and said nothing about it.
# An empty list is a failure to read, never "nothing to check".
# CT_CATALOG_AGREEMENT_CATALOG_ROOT / CT_CATALOG_AGREEMENT_REPROBUILD_SRC name
# the trees explicitly (the tests use them).
root_dir="$(cd "$(dirname "$root_lock")" && pwd)"
read_failure() {
	echo "repro-lock-catalog-agreement: $1. This is a failure to READ the pinned trees, not a statement about the siblings." >&2
	exit 2
}
flake_input_path() { # $1 = input name -> its store path
	command -v nix >/dev/null 2>&1 || read_failure "nix is not on PATH, so the flake's '$1' input cannot be located (set CT_CATALOG_AGREEMENT_CATALOG_ROOT and CT_CATALOG_AGREEMENT_REPROBUILD_SRC)"
	[ -f "$root_dir/flake.nix" ] || read_failure "$root_dir has no flake.nix to read the '$1' input from"
	case "$root_dir" in *'"'* | *"\\"* | *'$'*) read_failure "the path $root_dir cannot be spliced into a Nix expression" ;; esac
	local out
	out="$(nix eval --raw --impure --expr "(builtins.getFlake \"$root_dir\").inputs.\"$1\".outPath" 2>/dev/null)" ||
		read_failure "nix could not evaluate the flake's '$1' input"
	[ -d "$out" ] || read_failure "the flake's '$1' input evaluated to $out, which is not a directory"
	printf '%s\n' "$out"
}
catalog_root="${CT_CATALOG_AGREEMENT_CATALOG_ROOT:-${REPROBUILD_PACKAGES_ROOT:-}}"
[ -n "$catalog_root" ] || catalog_root="$(flake_input_path reprobuild-packages)" || exit 2
reprobuild_src="${CT_CATALOG_AGREEMENT_REPROBUILD_SRC:-}"
[ -n "$reprobuild_src" ] || reprobuild_src="$(flake_input_path reprobuild)" || exit 2

catalog_names=()
for interface in "$catalog_root"/packages/interfaces/*/; do
	[ -d "$interface" ] || continue
	interface="${interface%/}"
	catalog_names+=("${interface##*/}")
done
[ "${#catalog_names[@]}" -gt 0 ] || read_failure "the catalog $catalog_root has no packages/interfaces/<name>/ entries"

bundled_source="$reprobuild_src/libs/repro_project_dsl/src/repro_project_dsl/macros_a.nim"
[ -f "$bundled_source" ] || read_failure "$bundled_source, which declares BundledStdlibSelectors, does not exist"
bundled_text="$(<"$bundled_source")"
bundled_decl='const BundledStdlibSelectors\*?[^=]*=[[:space:]]*\[([^]]*)\]'
[[ $bundled_text =~ $bundled_decl ]] || read_failure "$bundled_source declares no \`const BundledStdlibSelectors = [...]\`"
bundled_body="${BASH_REMATCH[1]}"
declare -A bundled=()
literal='"([^"]+)"'
while [[ $bundled_body =~ $literal ]]; do
	bundled["${BASH_REMATCH[1]}"]=1
	bundled_body="${bundled_body#*\""${BASH_REMATCH[1]}"\"}"
done
[ "${#bundled[@]}" -gt 0 ] || read_failure "parsed no names from BundledStdlibSelectors in $bundled_source"

stdlib_packages="$reprobuild_src/libs/repro_dsl_stdlib/src/repro_dsl_stdlib/packages"
[ -d "$stdlib_packages" ] || read_failure "$stdlib_packages, the stdlib's package modules, does not exist"
stdlib_defines() { # $1 = package name -> 0 when the pinned stdlib defines it
	[ -f "$stdlib_packages/${1//-/_}.nim" ]
}

uses_catalog_package() { # $1 = recipe path -> prints the first catalog-only package it uses
	local recipe name
	recipe="$(<"$1")"
	for name in "${catalog_names[@]}"; do
		[ -z "${bundled[$name]:-}" ] || continue
		! stdlib_defines "$name" || continue
		[ ! -f "$siblings_root/$name/repro.nim" ] || continue
		if [[ $recipe == *"\"$name\""* || $recipe == *"\"$name "* ]]; then
			echo "$name"
			return 0
		fi
	done
	return 1
}

checked=0
mismatches=()
for member in "${members[@]}"; do
	sibling_lock="$siblings_root/$member/repro.lock"
	[ -f "$sibling_lock" ] || continue
	got="$(catalog_rev "$sibling_lock")"
	if [ -z "$got" ]; then
		sibling_recipe="$siblings_root/$member/repro.nim"
		if [ -f "$sibling_recipe" ] && used="$(uses_catalog_package "$sibling_recipe")"; then
			mismatches+=("$member uses the catalog package '$used' but its lock pins no reprobuild-packages; $root_lock pins $want")
		fi
		continue
	fi
	checked=$((checked + 1))
	if [ "$got" != "$want" ]; then
		mismatches+=("$member pins reprobuild-packages $got, $root_lock pins $want")
	fi
done

if [ "${#mismatches[@]}" -gt 0 ]; then
	echo "repro-lock-catalog-agreement: ${#mismatches[@]} lock(s) in the closure disagree with the root's package catalog:" >&2
	printf '  %s\n' "${mismatches[@]}" >&2
	echo "  Move the older side forward: refresh that sibling's lock onto the root's catalog, or the root onto the sibling's." >&2
	exit 1
fi
echo "repro-lock-catalog-agreement: $checked sibling lock(s) pin reprobuild-packages ${want:0:12}, as the root does"
