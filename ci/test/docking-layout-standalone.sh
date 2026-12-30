#!/usr/bin/env bash
#
# docking-layout-standalone.sh — the docking-layout package compiles with
# nothing of CodeTracer's on the path, and a package module that reaches into
# CodeTracer does not.
#
# `libs/ct-docking-layout` is a reusable library: its modules may import the
# standard library and each other, nothing else. `ci/test/front-end-layering.sh`
# holds that rule edge by edge; this script holds it at the compiler, which is
# what a consumer of the package would hit.
#
# It copies the package into a scratch directory INSIDE this checkout, at the
# package's own depth (so the repository's config.nims, which adds
# CodeTracer's source roots, is a parent of the copy exactly as it is of the
# real package), then:
#
#   GREEN  every package suite compiles with `--skipParentCfg` — only the
#          package root and its tests directory on the path — and the
#          package's copy of `assertion_tally` is CodeTracer's, byte for byte;
#   RED    each plant below, put into a copy of a package module, makes that
#          compile FAIL:
#            * `import headless_app/codetracer_panes` — CodeTracer's catalogue
#              by its search-root spelling;
#            * `import ../../common/contributed_pane_id` — the relative
#              spelling the core used for CodeTracer's contributed-pane
#              grammar while it lived under `src/frontend/headless_app/`;
#              from the package it names nothing.
#   CONTROL the first plant DOES compile when the parent config is read (no
#          `--skipParentCfg`): the plant is a real import that the standalone
#          compile refuses, not a typo that fails everywhere.
#
# Usage: bash ci/test/docking-layout-standalone.sh   (inside the dev shell)

set -uo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${root}" || exit 2

scratch_parent="${root}/build"
mkdir -p "${scratch_parent}"
scratch="$(mktemp -d "${scratch_parent}/docking-layout-standalone.XXXXXX")"
# The copy IS the scratch directory: build/<x>/src/ct_docking_layout is as deep
# below the repository root as libs/ct-docking-layout/src/ct_docking_layout.
cache="$(mktemp -d)"
trap 'rm -rf -- "${scratch:?}" "${cache:?}"' EXIT

pass=0
fail=0
ok() {
	echo "PASS  $1"
	pass=$((pass + 1))
}
bad() {
	echo "FAIL  $1"
	fail=$((fail + 1))
}

fresh_copy() {
	rm -rf -- "${scratch:?}/src" "${scratch:?}/tests"
	cp -r libs/ct-docking-layout/src libs/ct-docking-layout/tests "${scratch}/"
}

# compile FILE [extra nim flags...] — 0 when `nim check` accepts FILE.
compile() {
	local file="$1"
	shift
	(cd "$(dirname "${file}")" &&
		nim check --hints:off --warnings:off --nimcache:"${cache}" "$@" \
			"$(basename "${file}")") >"${cache}/out.log" 2>&1
}

# The package's suites use CodeTracer's whole-run assertion tally, as a copy
# in the package (it imports only the standard library), so they compile with
# nothing of CodeTracer's on the path. The copy must stay the same file.
if cmp -s src/common/assertion_tally.nim libs/ct-docking-layout/tests/assertion_tally.nim; then
	ok "the package's assertion_tally is CodeTracer's, byte for byte"
else
	bad "libs/ct-docking-layout/tests/assertion_tally.nim differs from src/common/assertion_tally.nim"
fi

fresh_copy
for t in "${scratch}"/tests/test_*.nim; do
	if compile "${t}" --skipParentCfg; then
		ok "standalone: $(basename "${t}")"
	else
		bad "standalone: $(basename "${t}") does not compile with only the package on the path"
		sed 's/^/      | /' "${cache}/out.log" | grep -m5 'Error'
	fi
done

plant() { # plant SPELLING — add an import to the package's layout_model copy
	fresh_copy
	printf '\nimport %s\n' "$1" >>"${scratch}/src/ct_docking_layout/layout_model.nim"
}

plant 'headless_app/codetracer_panes'
if compile "${scratch}/tests/test_layout_opaque_ids.nim" --skipParentCfg; then
	bad "a package module importing CodeTracer's codetracer_panes still compiles standalone"
else
	ok "a package module importing CodeTracer's codetracer_panes does not compile standalone"
fi
# The control for that plant: with the repository's config.nims read, the same
# import resolves, so the refusal above is the missing path and nothing else.
if compile "${scratch}/tests/test_layout_opaque_ids.nim" --path:src/frontend/viewmodel; then
	ok "control: the same plant compiles when CodeTracer's roots are on the path"
else
	bad "control: the plant does not compile even with CodeTracer's roots (the RED case proves nothing)"
	sed 's/^/      | /' "${cache}/out.log" | grep -m5 'Error'
fi

plant '../../common/contributed_pane_id'
if compile "${scratch}/tests/test_layout_opaque_ids.nim" --skipParentCfg; then
	bad "a package module importing a CodeTracer module by relative path still compiles standalone"
else
	ok "a package module importing a CodeTracer module by relative path does not compile standalone"
fi

echo "${pass} passed, ${fail} failed"
[ "${fail}" -eq 0 ]
