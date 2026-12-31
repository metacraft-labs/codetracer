#!/usr/bin/env bash
#
# editor-import-closure-test.sh — the contract suite for the binding
# exceptions of editor-import-closure.sh.
#
# The import routes past the gate are planted by the Nim suite
# (src/frontend/viewmodel/tests/unit/test_editor_async_closure.nim). This one
# plants foreign-function bindings, which need no builder: each case writes a
# one-module editor tree and an admission table, runs the real gate over them
# as a subprocess and requires the verdict, naming the check that decided it.
#
#   * a binding no row names reddens check 3;
#   * the same binding, named by a row, is green;
#   * a row whose binding is gone reddens check 9 (stale);
#   * a row that matches two bindings reddens check 9;
#   * after a binding the scanner cannot see, a `proc `$``, a second overload,
#     a `Foo[T] {.importjs.}` and a pragma below its header are not admitted
#     by the binding's row; a row named `-`, a prefix, a pattern or a
#     duplicate admits nothing;
#   * the real tree's rows are live.
#
# The fixture admission table is the real one with its rows for admitted
# libraries dropped (check 8 holds those against the vendored checkout, on the
# real tree) and its binding rows replaced by the case's own. Everything else
# in it, and the refused-pragma table, is the real file.
#
# USAGE  bash ci/test/editor-import-closure-test.sh

set -uo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
gate="${root}/ci/test/editor-import-closure.sh"
admission="${root}/src/common/editor_core_admission.nim"
scratch="$(mktemp -d)"
trap 'rm -rf "${scratch}"' EXIT

pass=0
fail=0

# make_admission OUT ROW... — the real admission table, its library rows
# dropped, its binding rows replaced by ROWs (each a complete Nim tuple).
make_admission() {
	local out="$1"
	shift
	local rows=""
	local r
	for r in "$@"; do rows+="${r}"$'\n'; done
	awk -v n="$#" -v rows="${rows}" '
	/^[[:space:]]*EditorCoreAdmittedLibraries\*?[[:space:]]*:/ {
		sub(/array\[[0-9]+,/, "array[0,")
		print
		skip = 1
		next
	}
	/^[[:space:]]*EditorCoreAdmittedBindings\*?[[:space:]]*:/ {
		sub(/array\[[0-9]+,/, "array[" n ",")
		print
		printf "%s", rows
		skip = 1
		next
	}
	skip && /^[[:space:]]*\]/ { skip = 0 }
	skip { next }
	{ print }
	' "${admission}" >"${out}"
}

# run_case NAME EXPECT(0|1) MUST-CONTAIN... — run the gate over ${tree} with
# ${table}; EXPECT 0 = green. Every further argument must appear in its output.
run_case() {
	local name="$1" expect="$2" out rc ok=1 needle
	shift 2
	out="$(KEYMAP_PACKAGE=keymap bash "${gate}" --editor-dir="${tree}/editor" \
		--search-root="${tree}" --admission="${table}" 2>&1)"
	rc=$?
	if [ "${expect}" -eq 0 ] && [ "${rc}" -ne 0 ]; then ok=0; fi
	if [ "${expect}" -ne 0 ] && [ "${rc}" -eq 0 ]; then ok=0; fi
	for needle in "$@"; do
		grep -qF -- "${needle}" <<<"${out}" || ok=0
	done
	if [ "${ok}" -eq 1 ]; then
		pass=$((pass + 1))
		echo "ok    ${name}"
	else
		fail=$((fail + 1))
		echo "FAIL  ${name} (gate exit ${rc}, expected $([ "${expect}" -eq 0 ] && echo green || echo red))"
		for needle in "$@"; do echo "      wanted: ${needle}"; done
		awk '{ print "      | " $0 }' <<<"${out}"
	fi
}

# plant NAME BODY — a one-module editor tree whose module is BODY after a
# first line naming a denied identifier in prose: check 5, the control for
# check 4's comment stripper, needs a subject in every tree.
plant() {
	tree="${scratch}/$1"
	rm -rf "${tree}"
	mkdir -p "${tree}/editor"
	printf '%s\n%s\n' '## Planted. It names addTimer in prose only.' "$2" >"${tree}/editor/core.nim"
	core="${tree}/editor/core.nim"
}

row() { # NAME FILE PRAGMA — a complete row with a reason and a scenario
	printf '    ("%s", "%s", "%s", "planted/100k", "a planted case"),' "$1" "$2" "$3"
}

BINDING='## A planted editor module.
proc plantedJs(x: cstring): cstring {.importjs: "String(@)".}
proc value*(): int = 42'

# --- the control: nothing bound, no rows ------------------------------------
plant control 'proc value*(): int = 42'
table="${scratch}/control.nim"
make_admission "${table}"
run_case "control: a tree with no binding and no rows is green" 0 \
	"OK  editor-core-binds-no-foreign-function" "OK  admitted-bindings-are-live: 0" \
	"0 failing"

# --- an unlisted binding -----------------------------------------------------
plant unlisted "${BINDING}"
table="${scratch}/unlisted.nim"
make_admission "${table}"
run_case "a binding no row names reddens check 3" 1 \
	"VIOLATION editor-core-binds-no-foreign-function: 1 finding(s)" \
	"core.nim:3: importjs (plantedJs)" "1 failing"

# --- the same binding, listed ------------------------------------------------
plant listed "${BINDING}"
table="${scratch}/listed.nim"
make_admission "${table}" "$(row plantedJs "${core}" importjs)"
run_case "the same binding, named by a row, is green" 0 \
	"1 admitted by EditorCoreAdmittedBindings" \
	"OK  admitted-bindings-are-live: 1" "0 failing"

# --- a row for the right binding and the wrong pragma -----------------------
plant wrong-pragma "${BINDING}"
table="${scratch}/wrong-pragma.nim"
make_admission "${table}" "$(row plantedJs "${core}" importc)"
run_case "a row naming another pragma admits nothing, and is stale" 1 \
	"VIOLATION editor-core-binds-no-foreign-function: 1 finding(s)" \
	"VIOLATION admitted-bindings-are-live" "declares no plantedJs with importc"

# --- a stale row --------------------------------------------------------------
plant stale 'proc value*(): int = 42'
table="${scratch}/stale.nim"
make_admission "${table}" "$(row plantedJs "${core}" importjs)"
run_case "a row whose binding is gone reddens check 9" 1 \
	"VIOLATION admitted-bindings-are-live: 1 finding(s)" \
	"plantedJs: stale" "OK  editor-core-binds-no-foreign-function" "1 failing"

# --- a row whose file is gone -------------------------------------------------
plant gone-file 'proc value*(): int = 42'
table="${scratch}/gone-file.nim"
make_admission "${table}" "$(row plantedJs "${tree}/editor/gone.nim" importjs)"
run_case "a row whose file is gone reddens check 9" 1 \
	"plantedJs: stale" "gone.nim does not exist" "1 failing"

# --- one row, two bindings ----------------------------------------------------
plant two-bindings '## A planted editor module.
proc plantedJs(x: cstring): cstring {.importjs: "String(@)".}
proc plantedJs(x: int): cstring {.importjs: "String(@)".}
proc value*(): int = 42'
table="${scratch}/two-bindings.nim"
make_admission "${table}" "$(row plantedJs "${core}" importjs)"
run_case "a row that matches two bindings reddens check 9" 1 \
	"admitted 2 findings" "declares 2 routines plantedJs with importjs" "1 failing"

# --- pragmas under the binding's header ------------------------------------------
plant under-header '## A planted editor module.
proc plantedJs(x: cstring): cstring {.importjs: "String(@)".}
  {.emit: "x".}
  {.importjs: "y".}
proc value*(): int = 42'
table="${scratch}/under-header.nim"
make_admission "${table}" "$(row plantedJs "${core}" importjs)"
run_case "pragmas under the binding's header are not admitted by its row" 1 \
	"VIOLATION editor-core-binds-no-foreign-function: 2 finding(s)" \
	"core.nim:4: emit (plantedJs)" "core.nim:5: importjs (plantedJs) in" "1 failing"

# --- an incomplete row ----------------------------------------------------------
plant incomplete "${BINDING}"
table="${scratch}/incomplete.nim"
make_admission "${table}" "    (\"plantedJs\", \"${core}\", \"importjs\", \"\", \"a planted case\"),"
run_case "a row with an empty field reddens check 9" 1 \
	"needs five non-empty fields"

# --- a row whose pragma is not refused ------------------------------------------
plant not-refused "${BINDING}"
table="${scratch}/not-refused.nim"
make_admission "${table}" "$(row plantedJs "${core}" importjs)" \
	"$(row value "${core}" noSideEffect)"
run_case "a row for a pragma that is not refused reddens check 9" 1 \
	"'noSideEffect' is not a refused pragma"

# --- a declared length that disagrees with the rows -----------------------------
plant miscount "${BINDING}"
table="${scratch}/miscount.nim"
make_admission "${table}" "$(row plantedJs "${core}" importjs)"
sed -i 's/EditorCoreAdmittedBindings\*: array\[1,/EditorCoreAdmittedBindings*: array[2,/' "${table}"
run_case "a table whose declared length is not its row count reddens check 0" 1 \
	"VIOLATION closure-instrument-is-non-vacuous" "admitted bindings parsed 1, declared '2'"

# --- the window after a binding the scanner cannot see ------------------------------
# The real binding opens a multi-line `{.importjs: """` that the line scanner
# does not read, exactly like this one. A pragma after it is credited to the
# last routine header above it; only a span on the routine's OWN header line
# can be admitted, and a row admits one declaration.
window() { # EXTRA — the window module with EXTRA after the binding
	printf '%s\n' 'when defined(js):' \
		'  proc plantedJs(x: cstring): cstring {.importjs: """' \
		'    String(#)""".}' "$1" 'proc value*(): int = 42'
}
plant window "$(window '  discard')"
table="${scratch}/window.nim"
make_admission "${table}" "$(row plantedJs "${core}" importjs)"
run_case "the window control: a listed binding and nothing after it is green" 0 \
	"OK  admitted-bindings-are-live: 1" "0 failing"

# shellcheck disable=SC2016 # a nim operator name, not a shell expansion
plant window-dollar "$(window '  proc `$`(x: int): string {.importjs: "JSON.stringify(@)".}')"
table="${scratch}/window-dollar.nim"
make_admission "${table}" "$(row plantedJs "${core}" importjs)"
run_case "a proc \`\$\` after the binding is not admitted by its row" 1 \
	"VIOLATION editor-core-binds-no-foreign-function: 1 finding(s)" "importjs (\`\$\`)" "1 failing"

plant window-overload "$(window '  proc plantedJs(x: int): cstring {.importjs: "String(@)".}')"
table="${scratch}/window-overload.nim"
make_admission "${table}" "$(row plantedJs "${core}" importjs)"
run_case "a second overload of the binding is not admitted by the same row" 1 \
	"VIOLATION admitted-bindings-are-live" "declares 2 routines plantedJs with importjs"

plant window-type "$(window '  type Foo[T] {.importjs: "Foo".} = object')"
table="${scratch}/window-type.nim"
make_admission "${table}" "$(row plantedJs "${core}" importjs)"
run_case "a Foo[T] {.importjs.} after the binding is not admitted by its row" 1 \
	"VIOLATION editor-core-binds-no-foreign-function: 1 finding(s)" "importjs (plantedJs) in" "1 failing"

plant window-next-line "$(window '  proc other(x: int): cint
    {.importc: "other".}')"
table="${scratch}/window-next-line.nim"
make_admission "${table}" "$(row other "${core}" importc)"
run_case "a pragma below its header line is not admitted" 1 \
	"VIOLATION editor-core-binds-no-foreign-function: 1 finding(s)" "importc (other)"

# --- rows that must not admit anything ------------------------------------------------
plant dash-row '{.emit: "x".}'
table="${scratch}/dash-row.nim"
make_admission "${table}" "$(row - "${core}" emit)"
run_case "a row named - does not admit an anonymous top-level pragma" 1 \
	"the routine field must be a Nim identifier" \
	"VIOLATION editor-core-binds-no-foreign-function: 1 finding(s)" "emit (-)"

plant prefix-row "${BINDING}"
table="${scratch}/prefix-row.nim"
make_admission "${table}" "$(row plantedJ "${core}" importjs)"
run_case "a row naming a prefix of the binding is stale (names compare exactly)" 1 \
	"plantedJ: stale"

plant pattern-row "${BINDING}"
table="${scratch}/pattern-row.nim"
make_admission "${table}" "$(row 'planted.*' "${core}" importjs)"
run_case "a row whose routine is a pattern is refused" 1 \
	"the routine field must be a Nim identifier"

plant duplicate-row "${BINDING}"
table="${scratch}/duplicate-row.nim"
make_admission "${table}" "$(row plantedJs "${core}" importjs)" "$(row plantedJs "${core}" importjs)"
run_case "a row listed twice reddens check 9" 1 \
	"plantedJs: listed twice"

# --- the real tree ---------------------------------------------------------------
# Not a verdict on the whole gate (check 8 needs the vendored library checked
# out): the rows of the real table are live against the real files.
out="$(bash "${gate}" 2>&1)"
if grep -qF "OK  admitted-bindings-are-live" <<<"${out}"; then
	pass=$((pass + 1))
	echo "ok    the real tree: every admitted binding is declared where its row says"
else
	fail=$((fail + 1))
	echo "FAIL  the real tree: an admitted binding is not live"
	awk '{ print "      | " $0 }' <<<"${out}"
fi

echo "editor-import-closure-test: ${pass} passed, ${fail} failed"
[ "${fail}" -eq 0 ]
