#!/usr/bin/env bash
#
# oracle-import-closure-test.sh — the contract suite for
# ci/test/oracle-import-closure.sh.
#
# WHY THIS EXISTS
# ---------------
# The closure gate's whole value is that it goes RED when a sentinel oracle can
# reach the editor model, however the reaching import is spelled and however
# many hops away it is. A gate nobody has watched fail is a script that has
# only ever been seen printing "OK". So this suite builds one synthetic tree
# per route and asserts, by check name, that the gate refuses it:
#
#   1. DIRECT     — the oracle imports a model module.
#   2. HELPER     — the oracle imports a helper that imports a model module:
#                   the route a scan of the oracle's own text cannot see, and
#                   the one the gate exists for. The finding must show the
#                   chain.
#   3. NEWLINE    — `import` alone on its line, the spec on the next.
#   4. WHEN       — a one-line `when true: import …`.
#   5. ALIAS      — a helper that is a SYMLINK to a model module: the same
#                   file under another path, caught by file identity.
#   6. ROOTED     — a non-relative spec resolved through a search root.
#   7. UNREADABLE — an import that resolves to nothing: a module whose own
#                   imports the gate never read.
#   8. REFUSED    — a line the extractor refuses to analyse (an import
#                   followed by a block comment that does not close on its
#                   line). `ci/lib/nim-imports.sh` asks each caller for a case
#                   that fails when a refused line is not reported; this is it.
#   9. NO MODEL   — an empty model directory: a denied set of nothing
#                   satisfies every "reaches no model module".
#  10. NO ORACLE  — an oracle path that is not a file.
#
# and the CONTROL, built by the same builder with no plant, which the gate
# must PASS — without it, a gate that refused every tree would satisfy all ten
# cases above.
#
# It runs in about a second and needs bash, awk and coreutils only: no Nim and
# no sibling checkout. `test_editor_async_laws.nim` runs it at compile time
# (through `src/frontend/viewmodel/tests/generators/oracle_closure.nim`) and
# asserts it passed, so every lane that compiles that suite runs it.
#
# USAGE
#   bash ci/test/oracle-import-closure-test.sh

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
gate="${repo_root}/ci/test/oracle-import-closure.sh"

failures=0
checks=0

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

# build_tree NAME — a fresh synthetic tree under the work directory:
#
#   <tree>/editor/model.nim     the model: one module, standing in for the
#                               mapping, the reconciler and the history layer
#   <tree>/lib/clean.nim        a helper that imports only std
#   <tree>/oracles/oracle.nim   the oracle, written by the caller
#
# ONE BUILDER for every route and the control, so the only difference between
# a refused tree and the passing one is the planted line.
build_tree() {
	local tree="${work}/$1"
	mkdir -p "${tree}/editor" "${tree}/lib" "${tree}/oracles"
	printf '%s\n' 'proc reconcileLike*(x: int): int = x + 1' >"${tree}/editor/model.nim"
	printf '%s\n' 'import std/strutils' \
		'proc cleanHelper*(s: string): int = s.find("[[")' >"${tree}/lib/clean.nim"
	printf '%s' "${tree}"
}

# run_gate TREE [EXTRA_ARG...] — the gate over TREE's oracle, with the tree's
# model directory denied and the tree itself as the only search root. ONE
# runner for every case, so no case can pass through a second spelling of the
# invocation.
run_gate() {
	local tree="$1"
	shift
	bash "${gate}" --model-dir="${tree}/editor" --search-root="${tree}" \
		"$@" "${tree}/oracles/oracle.nim" 2>&1
}

# expect NAME EXPECTED_STATUS ACTUAL_STATUS OUTPUT [MUST_CONTAIN...]
expect() {
	local name="$1" want_status="$2" got_status="$3" output="$4"
	shift 4
	checks=$((checks + 1))
	local ok=1
	if [ "${got_status}" != "${want_status}" ]; then
		ok=0
		echo "  [FAILED] ${name}: expected exit ${want_status}, got ${got_status}"
	fi
	local needle
	for needle in "$@"; do
		if ! grep -qF -- "${needle}" <<<"${output}"; then
			ok=0
			echo "  [FAILED] ${name}: output did not mention '${needle}'"
		fi
	done
	if [ "${ok}" -eq 1 ]; then
		echo "  [OK] ${name}"
	else
		failures=$((failures + 1))
		printf '%s\n' "${output}" | sed 's/^/        | /'
	fi
}

echo "=== ci/test/oracle-import-closure.sh contract suite ==="

# ---------------------------------------------------------------------------
# The control: no plant. Every check passes and the gate says so.
# ---------------------------------------------------------------------------
tree="$(build_tree control)"
printf '%s\n' 'import std/strutils' 'import ../lib/clean' \
	'proc oracle*(s: string): int = s.find("[[L0]]") + cleanHelper(s)' \
	>"${tree}/oracles/oracle.nim"
out="$(run_gate "${tree}")"
status=$?
expect "control: an oracle that imports std and a clean helper passes" \
	0 "${status}" "${out}" \
	"OK  oracle-closure-instrument-is-non-vacuous: 1 oracle(s), 2 closure module(s), 1 model module(s) denied" \
	"OK  oracle-closure-is-readable" \
	"OK  oracle-reaches-no-model-module" \
	"OK  oracle-import-specs-analysable" \
	"oracle-import-closure: 4 check(s), 0 failing"

# ---------------------------------------------------------------------------
# 1. DIRECT
# ---------------------------------------------------------------------------
tree="$(build_tree direct)"
printf '%s\n' 'import ../editor/model' \
	'proc oracle*(x: int): int = reconcileLike(x)' >"${tree}/oracles/oracle.nim"
out="$(run_gate "${tree}")"
status=$?
expect "1 direct: an oracle importing a model module is refused, by check" \
	1 "${status}" "${out}" \
	"VIOLATION oracle-reaches-no-model-module: 1 model module(s) in the closure" \
	"${tree}/oracles/oracle.nim -> ${tree}/editor/model.nim" \
	"oracle-import-closure: 4 check(s), 1 failing"

# ---------------------------------------------------------------------------
# 2. HELPER — the route the body scan cannot see
# ---------------------------------------------------------------------------
tree="$(build_tree helper)"
printf '%s\n' 'import ../editor/model' \
	'proc siteFrom*(x: int): int = reconcileLike(x)' >"${tree}/lib/sitefrom.nim"
printf '%s\n' 'import ../lib/sitefrom' \
	'proc oracle*(x: int): int = siteFrom(x)' >"${tree}/oracles/oracle.nim"
out="$(run_gate "${tree}")"
status=$?
expect "2 helper: a model module one hop past an innocuously named helper is refused, with the chain" \
	1 "${status}" "${out}" \
	"VIOLATION oracle-reaches-no-model-module: 1 model module(s) in the closure" \
	"${tree}/oracles/oracle.nim -> ${tree}/lib/sitefrom.nim -> ${tree}/editor/model.nim" \
	"OK  oracle-closure-is-readable"

# ---------------------------------------------------------------------------
# 3. NEWLINE — `import` alone on its line
# ---------------------------------------------------------------------------
tree="$(build_tree newline)"
printf '%s\n' 'import std/strutils' 'import' '  ../editor/model' \
	'proc oracle*(x: int): int = reconcileLike(x)' >"${tree}/oracles/oracle.nim"
out="$(run_gate "${tree}")"
status=$?
expect "3 newline: a newline-continued import of a model module is refused" \
	1 "${status}" "${out}" \
	"VIOLATION oracle-reaches-no-model-module" \
	"${tree}/oracles/oracle.nim -> ${tree}/editor/model.nim"

# ---------------------------------------------------------------------------
# 4. WHEN — a one-line conditional import
# ---------------------------------------------------------------------------
tree="$(build_tree when)"
printf '%s\n' 'when true: import ../editor/model' \
	'proc oracle*(x: int): int = reconcileLike(x)' >"${tree}/oracles/oracle.nim"
out="$(run_gate "${tree}")"
status=$?
expect "4 when: a one-line conditional import of a model module is refused" \
	1 "${status}" "${out}" \
	"VIOLATION oracle-reaches-no-model-module" \
	"${tree}/oracles/oracle.nim -> ${tree}/editor/model.nim"

# ---------------------------------------------------------------------------
# 5. ALIAS — the model module under another path
# ---------------------------------------------------------------------------
tree="$(build_tree alias)"
ln -s ../editor/model.nim "${tree}/lib/innocent.nim"
printf '%s\n' 'import ../lib/innocent' \
	'proc oracle*(x: int): int = reconcileLike(x)' >"${tree}/oracles/oracle.nim"
out="$(run_gate "${tree}")"
status=$?
expect "5 alias: a symlink to a model module is the model module, by file identity" \
	1 "${status}" "${out}" \
	"VIOLATION oracle-reaches-no-model-module" \
	"${tree}/oracles/oracle.nim -> ${tree}/lib/innocent.nim"

# ---------------------------------------------------------------------------
# 6. ROOTED — a non-relative spec resolved through a search root
# ---------------------------------------------------------------------------
tree="$(build_tree rooted)"
printf '%s\n' 'import editor/model' \
	'proc oracle*(x: int): int = reconcileLike(x)' >"${tree}/oracles/oracle.nim"
out="$(run_gate "${tree}")"
status=$?
expect "6 rooted: a model module reached through a search root is refused" \
	1 "${status}" "${out}" \
	"VIOLATION oracle-reaches-no-model-module" \
	"${tree}/oracles/oracle.nim -> ${tree}/editor/model.nim"

# ---------------------------------------------------------------------------
# 7. UNREADABLE — an import that resolves to nothing
# ---------------------------------------------------------------------------
tree="$(build_tree unreadable)"
printf '%s\n' 'import nowhere/missing' \
	'proc oracle*(x: int): int = x' >"${tree}/oracles/oracle.nim"
out="$(run_gate "${tree}")"
status=$?
expect "7 unreadable: an import the gate cannot resolve is a finding, not a leaf" \
	1 "${status}" "${out}" \
	"VIOLATION oracle-closure-is-readable: 1 import(s) could not be resolved" \
	"${tree}/oracles/oracle.nim: nowhere/missing" \
	"OK  oracle-reaches-no-model-module"

# ---------------------------------------------------------------------------
# 8. REFUSED — a line the extractor will not guess at
# ---------------------------------------------------------------------------
tree="$(build_tree refused)"
printf '%s\n' 'import ../editor/model #[ a note' 'that continues ]#' \
	'proc oracle*(x: int): int = reconcileLike(x)' >"${tree}/oracles/oracle.nim"
out="$(run_gate "${tree}")"
status=$?
expect "8 refused: a line the extractor refuses fails the gate rather than vanishing" \
	1 "${status}" "${out}" \
	"VIOLATION oracle-import-specs-analysable: the extractor refused 1 distinct line(s)" \
	"import ../editor/model #[ a note"

# ---------------------------------------------------------------------------
# 9. NO MODEL — a denied set of nothing
# ---------------------------------------------------------------------------
tree="$(build_tree nomodel)"
rm -f "${tree}/editor/model.nim"
printf '%s\n' 'import std/strutils' \
	'proc oracle*(s: string): int = s.find("[[")' >"${tree}/oracles/oracle.nim"
out="$(run_gate "${tree}")"
status=$?
expect "9 no model: an empty model directory fails the instrument check" \
	1 "${status}" "${out}" \
	"VIOLATION oracle-closure-instrument-is-non-vacuous" \
	"model modules under ${tree}/editor=0"

# ---------------------------------------------------------------------------
# 10. NO ORACLE — the oracle named is not there
# ---------------------------------------------------------------------------
tree="$(build_tree nooracle)"
out="$(run_gate "${tree}")"
status=$?
expect "10 no oracle: an oracle path that is not a file fails the instrument check" \
	1 "${status}" "${out}" \
	"VIOLATION oracle-closure-instrument-is-non-vacuous" \
	"${tree}/oracles/oracle.nim: no such file"

echo "oracle-import-closure contract: ${checks} case(s), ${failures} failing"
[ "${failures}" -eq 0 ]
