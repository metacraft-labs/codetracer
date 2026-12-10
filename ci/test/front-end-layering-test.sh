#!/usr/bin/env bash
#
# front-end-layering-test.sh — the contract suite for front-end-layering.sh.
#
# A boundary gate that has only ever been seen green has not been seen to
# work. Each case below builds a small synthetic tree laid out like
# src/frontend, plants ONE violation in it, and requires the gate to go red on
# it; the control is the same tree without the plant, and it must be green.
# Two cases plant the import through spellings a line-oriented grep misses (a
# newline-continued import and `from … import`), so a regression in the shared
# extractor shows here too. The baseline's ratchet is held in both directions:
# a baselined violation is green, a baseline line that matches nothing is red.
#
# No mocks: the subject is the real gate script run as a subprocess over a
# real (temporary) directory tree.
#
# USAGE  bash ci/test/front-end-layering-test.sh

set -uo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
gate="${root}/ci/test/front-end-layering.sh"
scratch="$(mktemp -d)"
trap 'rm -rf "${scratch}"' EXIT

pass=0
fail=0

put() {
	mkdir -p "$(dirname "$1")"
	printf '%s\n' "$2" >"$1"
}

# A clean tree with one module in every classified layer and only legal edges
# between them.
make_tree() {
	local t="$1"
	rm -rf "${t}"
	mkdir -p "${t}/ci/test"
	put "${t}/src/frontend/viewmodel/editor/text_store.nim" 'import std/strutils'
	put "${t}/src/frontend/viewmodel/editor/wrap.nim" 'import ./text_store
import regex'
	put "${t}/libs/ct-docking-layout/src/ct_docking_layout/layout_model.nim" 'import std/[options, tables]'
	put "${t}/libs/ct-docking-layout/src/ct_docking_layout/auto_hide_hover.nim" 'import ./layout_model'
	put "${t}/libs/ct-docking-layout/src/ct_docking_layout.nim" 'import ct_docking_layout/[layout_model, auto_hide_hover]'
	put "${t}/src/frontend/headless_app/desktop_panes.nim" 'import ct_docking_layout/layout_model
import ../../common/types'
	put "${t}/src/frontend/headless_app/codetracer_panes.nim" 'import ct_docking_layout/layout_model
import ct_docking_layout/auto_hide_hover
import ../../common/contributed_pane_id'
	put "${t}/src/common/contributed_pane_id.nim" 'import std/strutils'
	put "${t}/src/frontend/viewmodel/viewmodels/word_wrap_setting.nim" 'import ../editor/wrap
import ../backend/backend_service'
	put "${t}/src/frontend/viewmodel/backend/backend_service.nim" 'import std/options'
	put "${t}/src/frontend/viewmodel/host/word_wrap_preference.nim" 'import std/os
import ../viewmodels/word_wrap_setting'
	put "${t}/src/frontend/tui/app/editor_view.nim" 'import ../../viewmodel/viewmodels/word_wrap_setting'
	put "${t}/src/frontend/gpui/app/leaves.nim" 'import std/strutils'
	put "${t}/src/frontend/ui/flow.nim" 'import std/strutils'
	put "${t}/src/frontend/kdom.nim" 'import std/strutils'
	put "${t}/src/common/types.nim" 'import std/strutils'
}

# run_case NAME EXPECT(0|1) — run the gate over ${tree}; EXPECT 0 = green.
run_case() {
	local name="$1" expect="$2" out rc
	out="$(bash "${gate}" --root="${tree}" 2>&1)"
	rc=$?
	if { [ "${expect}" -eq 0 ] && [ "${rc}" -eq 0 ]; } ||
		{ [ "${expect}" -ne 0 ] && [ "${rc}" -ne 0 ]; }; then
		pass=$((pass + 1))
		echo "ok    ${name}"
	else
		fail=$((fail + 1))
		echo "FAIL  ${name} (gate exit ${rc}, expected $([ "${expect}" -eq 0 ] && echo green || echo red))"
		awk '{ print "      | " $0 }' <<<"${out}"
	fi
}

tree="${scratch}/t"

make_tree "${tree}"
run_case "control: a clean tree is green" 0

plant() { # plant FILE CONTENT — append CONTENT to FILE in a fresh tree
	make_tree "${tree}"
	printf '%s\n' "$2" >>"${tree}/$1"
}

plant src/frontend/viewmodel/editor/wrap.nim 'import ../viewmodels/word_wrap_setting'
run_case "editor core imports a ViewModel" 1

plant libs/ct-docking-layout/src/ct_docking_layout/layout_model.nim 'import tui/app/editor_view'
run_case "layout core imports a terminal view" 1

plant libs/ct-docking-layout/src/ct_docking_layout/auto_hide_hover.nim 'import common/types'
run_case "layout core imports a CodeTracer shared module" 1

plant libs/ct-docking-layout/src/ct_docking_layout/auto_hide_hover.nim 'import headless_app/desktop_panes'
run_case "layout core imports CodeTracer's pane catalogue beside it" 1

plant libs/ct-docking-layout/src/ct_docking_layout/layout_model.nim 'import headless_app/codetracer_panes'
run_case "layout core imports CodeTracer's panes module (catalogue, vocabulary, defaults)" 1

plant libs/ct-docking-layout/src/ct_docking_layout.nim 'import ../../../src/common/types'
run_case "the docking package's facade reaches into CodeTracer by a relative path" 1

plant src/frontend/viewmodel/editor/text_store.nim 'import isonim_tui/text/width'
run_case "editor core imports a front-end package" 1

plant src/frontend/viewmodel/editor/text_store.nim 'import ct_docking_layout/layout_model'
run_case "one core imports the other" 1

plant src/frontend/viewmodel/viewmodels/word_wrap_setting.nim 'import ../../ui/flow'
run_case "ViewModel imports the desktop UI" 1

plant src/frontend/viewmodel/viewmodels/word_wrap_setting.nim 'import
  ../../gpui/app/leaves'
run_case "ViewModel imports a GPUI view through a newline-continued import" 1

plant src/frontend/viewmodel/viewmodels/word_wrap_setting.nim 'from ../../tui/app/editor_view import nil'
run_case "ViewModel imports a terminal view through from-import" 1

plant src/frontend/viewmodel/viewmodels/word_wrap_setting.nim 'import std/osproc'
run_case "ViewModel imports a process-spawning module" 1

plant src/frontend/viewmodel/viewmodels/word_wrap_setting.nim 'import ../host/word_wrap_preference'
run_case "ViewModel imports a live host adapter" 1

plant src/frontend/viewmodel/viewmodels/word_wrap_setting.nim 'import std/dom'
run_case "ViewModel imports the DOM" 1

plant src/frontend/viewmodel/host/word_wrap_preference.nim 'import ../../zgui/app/x'
mkdir -p "${tree}/src/frontend/zgui/app" && put "${tree}/src/frontend/zgui/app/x.nim" 'discard'
run_case "host adapter imports a zgui view" 1

plant src/common/types.nim 'import ../frontend/kdom'
run_case "shared module imports a view" 1

plant src/common/types.nim 'import ./chain'
put "${tree}/src/common/chain.nim" 'import ../frontend/kdom'
run_case "a view reached through two shared modules" 1

plant src/frontend/ui/flow.nim 'import ../kdom'
put "${tree}/src/frontend/desktop_utils.nim" 'import ./kdom
import ./ui/flow'
run_case "control: a shared module no ViewModel reaches may import a view" 0

plant src/frontend/viewmodel/viewmodels/word_wrap_setting.nim 'import #[ opened here
  ]# ../../ui/flow'
run_case "an import line the extractor cannot analyse is a finding" 1

# The ratchet, both ways.
plant src/frontend/viewmodel/viewmodels/word_wrap_setting.nim 'import ../../ui/flow'
put "${tree}/ci/test/front-end-layering.allow" '# baseline
vm-imports-view src/frontend/viewmodel/viewmodels/word_wrap_setting.nim src/frontend/ui/flow.nim  # owner: an issue'
run_case "a baselined violation is green" 0

make_tree "${tree}"
put "${tree}/ci/test/front-end-layering.allow" 'vm-imports-view src/frontend/viewmodel/viewmodels/word_wrap_setting.nim src/frontend/ui/flow.nim  # fixed since'
run_case "a baseline line that matches no violation is red" 1

# A CORE IMPORTS NO MODULE OF THIS REPOSITORY, NOT EVEN A BASELINED ONE.
#
# The baseline may still carry a core's import of an outside PACKAGE: moving a
# module between repositories is a decision of its own, and the editor core's
# `isonim_tui/text/width` lines wait on it. A module of THIS repository in a
# core's imports is CodeTracer's code inside the core, and it is never waited
# on: it moves to the ViewModel layer beside the core (the editor core's row
# projection onto CodeTracer's `EditorRow` vocabulary was the last one). The
# report ignores the baseline, so this reads the tree as it is, not as the
# baseline excuses it. A resolved import is reported as a repository path
# ending in `.nim`; an outside package is reported by its import spec.
#
# core_repository_imports DIR — prints DIR's core-imports-outside findings
# whose imported side is a repository module. Returns 1, printing why, when
# the report did not run over at least one module.
core_repository_imports() {
	local out rc summary
	out="$(bash "${gate}" --report --root="$1" 2>"${scratch}/report.err")"
	rc=$?
	summary="$(awk '/^[0-9]+ violation\(s\) over [0-9]+ module\(s\)$/ && $4 > 0' "${scratch}/report.err")"
	if [ "${rc}" -ne 0 ] || [ -z "${summary}" ]; then
		echo "the report did not run (exit ${rc}): $(cat "${scratch}/report.err")"
		return 1
	fi
	awk '$1 == "core-imports-outside" && $3 ~ /\.nim$/' <<<"${out}"
}

# check_core_repository_imports NAME DIR EXPECT(0|1) — EXPECT 0: DIR's cores
# import no repository module; EXPECT 1: they import at least one.
check_core_repository_imports() {
	local name="$1" dir="$2" expect="$3" found rc
	found="$(core_repository_imports "${dir}")"
	rc=$?
	if [ "${rc}" -eq 0 ] &&
		{ { [ "${expect}" -eq 0 ] && [ -z "${found}" ]; } ||
			{ [ "${expect}" -ne 0 ] && [ -n "${found}" ]; }; }; then
		pass=$((pass + 1))
		echo "ok    ${name}"
	else
		fail=$((fail + 1))
		echo "FAIL  ${name} (expected $([ "${expect}" -eq 0 ] && echo none || echo a finding))"
		awk '{ print "      | " $0 }' <<<"${found}"
	fi
}

make_tree "${tree}"
check_core_repository_imports "control: a clean tree's cores import no repository module" "${tree}" 0

plant src/frontend/viewmodel/editor/text_store.nim 'import ../../../common/types'
put "${tree}/ci/test/front-end-layering.allow" 'core-imports-outside src/frontend/viewmodel/editor/text_store.nim src/common/types.nim  # baselined'
run_case "control: the gate itself is green on a baselined core import" 0
check_core_repository_imports "a baselined core import of a repository module is still found" "${tree}" 1

plant src/frontend/viewmodel/editor/text_store.nim 'import isonim_tui/text/width'
put "${tree}/ci/test/front-end-layering.allow" 'core-imports-outside src/frontend/viewmodel/editor/text_store.nim isonim_tui/text/width  # baselined'
check_core_repository_imports "a baselined core import of an outside package is not a repository module" "${tree}" 0

check_core_repository_imports "the repository's cores import no repository module, baselined or not" "${root}" 0

# And the real tree, against the committed baseline.
out="$(bash "${gate}" 2>&1)"
rc=$?
if [ "${rc}" -eq 0 ]; then
	pass=$((pass + 1))
	echo "ok    the repository is green against its baseline"
else
	fail=$((fail + 1))
	echo "FAIL  the repository is red against its baseline"
	awk '{ print "      | " $0 }' <<<"${out}"
fi

echo "${pass} passed, ${fail} failed"
[ "${fail}" -eq 0 ]
