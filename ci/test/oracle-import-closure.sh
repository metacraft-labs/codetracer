#!/usr/bin/env bash
#
# oracle-import-closure.sh — A SENTINEL ORACLE CAN REACH NO MODULE OF THE
# EDITOR MODEL, THROUGH ANY CHAIN OF IMPORTS.
#
# WHY THIS EXISTS
# ---------------
# Three of the editor model's laws are graded against an oracle that has to be
# independent of the code under test: LAW-D1 (where an anchor is, found by
# re-scanning the new document for planted markers), LAW-V5 (where a mapped
# result's evidence region is, found the same way) and LAW-H1 (what undo must
# return to, computed by removing markers with `find` and slicing). An oracle
# that reached the change-set mapping, the reconciler or the history layer
# would agree with the model for the reason the model agrees with itself, and
# no assertion about either side's ANSWER could tell the two apart.
#
# Each law suite also scans its oracle's own text for the spellings a second
# copy of the model would need (`mapPos`, `rebase(`, `ChangeSet`, …). That scan
# reads one stretch of source. A helper defined beside the oracle under a name
# the list does not hold, and called from it, reaches the reconciler with the
# scan green. Measured before this gate existed: LAW-V5's oracle shared a
# module with imports of `change_set` and `reconcile`, and a helper `siteFrom`
# that called `reconcile`, called from the oracle, left every case of
# `test_editor_async_laws.nim` green, the body scan included.
#
# So the property is asserted about what the oracle can REACH: the transitive
# import closure of the module that defines it holds no module of the editor
# model. A module the oracle cannot import is a module it cannot call, under
# any name. The body scan stays as a second guard over what the oracle's own
# text says; this is the one that renaming a helper cannot walk past.
#
# WHAT IS DENIED: THE WHOLE MODEL DIRECTORY, NOT A LIST OF THREE MODULES
# ----------------------------------------------------------------------
# The rule names mapping, reconciliation and history, and those are spread
# over `change_set`, `anchor`, `range_set`, `selection`, `transaction`,
# `reconcile`, `document_version`, `history` and `collab_text` today. A list of
# them is a transcription, and the next mapping module added to the directory
# would be outside it with nothing to say so. Every `.nim` under the model
# directory (`find -L`, so a symlinked module and a subdirectory are in it) is
# denied, which is what "imports only `std` and the corpus" amounts to.
#
# A module is matched by FILE IDENTITY (`-ef`: same device and inode), not by
# its path. `tests/oracles/helper.nim` that is a symlink to
# `editor/reconcile.nim`, or a spec that reaches the model through
# `../oracles/../../editor/…`, is the same file under another name, and a path
# prefix test would let both through.
#
# THE EXTRACTOR IS THE SHARED ONE
# -------------------------------
# What a file imports is answered by `nim_imports` from `ci/lib/nim-imports.sh`,
# sourced and unmodified — the extractor the SDK facade, plugin and editor
# closure gates call. The routes a hand-written import scan misses (an import
# continued on the next line, two statements on one line, a one-line `when`,
# a quoted spec, a block comment) are closed there and stay closed here. Path
# normalisation is `normpath` from `ci/lib/nim-closure.sh`, for the same
# reason.
#
# The resolver and the walk below are this gate's own, and that is a known
# cost rather than an oversight: `editor-import-closure.sh` has a resolver and
# a walk too, but they live in that gate, read its globals (the sibling
# package roots, the admitted-library table) and are quoted by mutation arms,
# and `ci/lib/nim-closure.sh`'s header records why they were not hoisted. What
# this resolver does differently is the direction it fails in: anything it
# cannot resolve to a file is a finding (check 1), never a module silently
# left out of the closure.
#
# A SPEC IS RESOLVED THE WAY THE LANES RESOLVE IT
# -----------------------------------------------
#   1. against the importing file's own directory;
#   2. unless it is explicitly relative (`./…`, `../…`), against each search
#      root in turn — by default the `--path` entries the ViewModel lanes
#      compile with (`src/frontend/viewmodel`, `src/frontend`, `src`, `.`);
#   3. `std/…` and `system` are the standard library, outside this repository,
#      and are leaves: nothing in them imports the model.
# Anything else does not resolve, and an oracle module that imports the corpus
# reaches `isonim_tui/text/width` that way. Resolve it with
# `--search-root=<isonim-tui checkout>/src` when an oracle needs the corpus;
# none does today. A bare stdlib name (`import strutils`) does not resolve
# either: write `std/strutils`, so this gate can tell the library from a module
# of ours with the same name.
#
# THE EXTRACTOR'S REFUSALS ARE FINDINGS
# -------------------------------------
# `nim_imports` refuses to analyse a few shapes rather than guess at them
# (see its header) and reports each refused line in a log. This gate opens the
# log and turns a non-empty one into a failing check (check 3): a refused line
# is a line whose imports were NOT checked. `ci/test/oracle-import-closure-test.sh`
# plants one and requires this gate to fail on it.
#
# USAGE
#   bash ci/test/oracle-import-closure.sh ORACLE.nim...
#   bash ci/test/oracle-import-closure.sh --list-closure ORACLE.nim...
#   bash ci/test/oracle-import-closure.sh [--model-dir=DIR] [--search-root=DIR]... ORACLE.nim...
#
# ORACLE paths are repository-relative or absolute. `--model-dir` and
# `--search-root` exist for `ci/test/oracle-import-closure-test.sh`, which
# builds a synthetic tree per route; they change what is checked OVER, not
# what is checked. Exit status 0 when every check passes, 1 when one fails,
# 2 on a usage error.
#
# CALLERS: the three law suites run it at COMPILE TIME, through
# `src/frontend/viewmodel/tests/generators/oracle_closure.nim`, on the module
# that defines the oracle each law calls — so the check follows the oracle
# wherever it is moved, on every backend the suites compile to.

set -uo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${root}" || exit 1

# THE EXTRACTOR AND THE NORMALISER, SOURCED RATHER THAN RE-DERIVED — see the
# header. SC1091 is disabled for the reason `ci/lint/nim.sh` gives: the
# pre-commit hook runs shellcheck without `-x` and cannot follow the file.
# shellcheck source=ci/lib/nim-imports.sh disable=SC1091
. "${root}/ci/lib/nim-imports.sh"
# shellcheck source=ci/lib/nim-closure.sh disable=SC1091
. "${root}/ci/lib/nim-closure.sh"

MODEL_DIR="src/frontend/viewmodel/editor"
SEARCH_ROOTS=()
LIST_ONLY=0
ORACLES=()

# repo_relative PATH — PATH without this checkout's root in front of it, so a
# caller that passes absolute paths (the law suites do: they compute them at
# compile time) gets findings that read the same as everyone else's.
repo_relative() {
	case "$1" in
	"${root}"/*) printf '%s' "${1#"${root}"/}" ;;
	*) printf '%s' "$1" ;;
	esac
}

while [ $# -gt 0 ]; do
	case "$1" in
	--model-dir=*)
		MODEL_DIR="$(repo_relative "${1#*=}")"
		shift
		;;
	--search-root=*)
		SEARCH_ROOTS+=("$(repo_relative "${1#*=}")")
		shift
		;;
	--list-closure)
		LIST_ONLY=1
		shift
		;;
	-h | --help)
		sed -n '2,104p' "$0" | sed 's/^# \{0,1\}//'
		exit 0
		;;
	--)
		shift
		while [ $# -gt 0 ]; do
			ORACLES+=("$(normpath "$(repo_relative "$1")")")
			shift
		done
		;;
	-*)
		echo "ERROR: unknown argument: $1" >&2
		exit 2
		;;
	*)
		ORACLES+=("$(normpath "$(repo_relative "$1")")")
		shift
		;;
	esac
done

if [ "${#ORACLES[@]}" -eq 0 ]; then
	echo "ERROR: name at least one oracle module" >&2
	exit 2
fi

if [ "${#SEARCH_ROOTS[@]}" -eq 0 ]; then
	# Mirrors the `--path` entries the ViewModel lanes compile with
	# (ci/lib/test-lane-files.sh `test_lane_extra_flags`) plus config.nims —
	# the same list `editor-import-closure.sh` walks with.
	SEARCH_ROOTS=("src/frontend/viewmodel" "src/frontend" "src" ".")
fi

nim_imports_open_unanalysable_log

checks=0
failures=0

check_ok() {
	checks=$((checks + 1))
	echo "OK  $1"
}

check_failed() {
	checks=$((checks + 1))
	failures=$((failures + 1))
	echo "VIOLATION $1"
}

detail() { echo "              $1"; }

is_stdlib_spec() {
	case "$1" in
	std/* | system) return 0 ;;
	esac
	return 1
}

# resolve_spec SPEC IMPORTER — the file SPEC names when IMPORTER imports it, or
# nothing. See the header for the order.
resolve_spec() {
	local spec="$1" importer="$2" candidate r
	candidate="$(normpath "$(dirname "${importer}")/${spec}.nim")"
	if [ -n "${candidate}" ] && [ -f "${candidate}" ]; then
		printf '%s' "${candidate}"
		return 0
	fi
	# An explicitly relative spec is only ever the importer's own directory.
	case "${spec}" in
	./* | ../*) return 0 ;;
	esac
	for r in "${SEARCH_ROOTS[@]}"; do
		candidate="$(normpath "${r}/${spec}.nim")"
		if [ -n "${candidate}" ] && [ -f "${candidate}" ]; then
			printf '%s' "${candidate}"
			return 0
		fi
	done
	return 0
}

# ---------------------------------------------------------------------------
# The walk. Breadth-first from the oracles; every module entered once, keyed
# on its normalised path, so a cycle costs one visit and the walk ends. Each
# module's importer is kept so a finding can show the chain that reached it,
# which is what a reader needs when the offending import is two hops away
# from the oracle — the case this gate exists for.
# ---------------------------------------------------------------------------
declare -A seen=()
declare -A importer_of=()
closure=()
unresolved=()
queue=()
for oracle in "${ORACLES[@]}"; do
	if [ -z "${seen[${oracle}]+x}" ]; then
		seen["${oracle}"]=1
		queue+=("${oracle}")
	fi
done
while [ "${#queue[@]}" -gt 0 ]; do
	cur="${queue[0]}"
	queue=("${queue[@]:1}")
	[ -f "${cur}" ] || continue
	closure+=("${cur}")
	while IFS= read -r spec; do
		[ -n "${spec}" ] || continue
		is_stdlib_spec "${spec}" && continue
		resolved="$(resolve_spec "${spec}" "${cur}")"
		if [ -z "${resolved}" ]; then
			unresolved+=("${cur}: ${spec}")
			continue
		fi
		if [ -z "${seen[${resolved}]+x}" ]; then
			seen["${resolved}"]=1
			importer_of["${resolved}"]="${cur}"
			queue+=("${resolved}")
		fi
	done < <(nim_imports "${cur}")
done

if [ "${LIST_ONLY}" -eq 1 ]; then
	printf '%s\n' "${closure[@]}"
	exit 0
fi

# chain_to MODULE — "root -> … -> MODULE", following the importer recorded for
# each module back to the oracle it was reached from.
chain_to() {
	local m="$1" chain="$1"
	while [ -n "${importer_of[${m}]+x}" ]; do
		m="${importer_of[${m}]}"
		chain="${m} -> ${chain}"
	done
	printf '%s' "${chain}"
}

model_modules=()
while IFS= read -r f; do
	[ -n "${f}" ] && model_modules+=("${f}")
done < <(find -L "${MODEL_DIR}" -type f -name '*.nim' 2>/dev/null | sort)

echo "oracle-import-closure: model dir ${MODEL_DIR}"
echo "              ${#ORACLES[@]} oracle module(s): ${ORACLES[*]}"

# ---------------------------------------------------------------------------
# Check 0 — THE INSTRUMENT, before anything is asserted with it.
#
# A walk that read nothing and a model directory that held nothing satisfy
# every "reaches no model module" there is. So: every oracle named is a file
# the walk entered, and the denied set is not empty.
# ---------------------------------------------------------------------------
missing=()
for oracle in "${ORACLES[@]}"; do
	case "${oracle}" in
	*.nim) [ -f "${oracle}" ] || missing+=("${oracle}: no such file") ;;
	*) missing+=("${oracle}: not a .nim module") ;;
	esac
done
if [ "${#missing[@]}" -eq 0 ] && [ "${#model_modules[@]}" -gt 0 ] &&
	[ "${#closure[@]}" -ge "${#ORACLES[@]}" ]; then
	check_ok "oracle-closure-instrument-is-non-vacuous: ${#ORACLES[@]} oracle(s), ${#closure[@]} closure module(s), ${#model_modules[@]} model module(s) denied"
else
	check_failed "oracle-closure-instrument-is-non-vacuous"
	for m in "${missing[@]}"; do detail "${m}"; done
	detail "closure=${#closure[@]} model modules under ${MODEL_DIR}=${#model_modules[@]}"
	detail "An empty walk or an empty denied set satisfies every rule written over it."
fi

# ---------------------------------------------------------------------------
# Check 1 — every import in the closure RESOLVES or is the standard library.
#
# An import this gate cannot resolve is a module whose own imports it never
# read, and the model may be one hop past it.
# ---------------------------------------------------------------------------
if [ "${#unresolved[@]}" -eq 0 ]; then
	check_ok "oracle-closure-is-readable: every non-std import in the closure resolves to a file"
else
	check_failed "oracle-closure-is-readable: ${#unresolved[@]} import(s) could not be resolved"
	printf '              %s\n' "${unresolved[@]}"
	detail "A module this gate cannot read is a module whose imports it did not check."
fi

# ---------------------------------------------------------------------------
# Check 2 — THE RULE: no module of the model in the closure.
# ---------------------------------------------------------------------------
reached=()
for c in "${closure[@]}"; do
	for m in "${model_modules[@]}"; do
		if [ "${c}" -ef "${m}" ]; then
			reached+=("$(chain_to "${c}")")
			break
		fi
	done
done
if [ "${#reached[@]}" -eq 0 ]; then
	check_ok "oracle-reaches-no-model-module: none of ${#model_modules[@]} model module(s) in ${#closure[@]} closure module(s)"
else
	check_failed "oracle-reaches-no-model-module: ${#reached[@]} model module(s) in the closure"
	printf '              %s\n' "${reached[@]}"
	detail "An oracle that can reach the model can agree with it for the reason the"
	detail "model agrees with itself. Keep the oracle in a module that imports only"
	detail "std (and the corpus), and give it plain values rather than model types."
fi

# ---------------------------------------------------------------------------
# Check 3 — the extractor's refusals become findings.
#
# SORTED AND DEDUPLICATED: a module can be read more than once, and a count of
# raw log lines would report one refused line as several.
# ---------------------------------------------------------------------------
refusals=0
if [ -n "${IMPORT_UNANALYSABLE_LOG:-}" ] && [ -s "${IMPORT_UNANALYSABLE_LOG}" ]; then
	refusals="$(sort -u <"${IMPORT_UNANALYSABLE_LOG}" | wc -l | tr -d ' ')"
fi
if [ "${refusals}" -eq 0 ]; then
	check_ok "oracle-import-specs-analysable: the extractor refused no line in the closure"
else
	check_failed "oracle-import-specs-analysable: the extractor refused ${refusals} distinct line(s)"
	sort -u <"${IMPORT_UNANALYSABLE_LOG}" | sed 's/^/              /'
	detail "Refusing to analyse is safe for a guard; guessing is not. A refused"
	detail "line is a line whose imports were NOT checked, so it is a finding."
fi

echo "oracle-import-closure: ${checks} check(s), ${failures} failing"
[ "${failures}" -eq 0 ]
