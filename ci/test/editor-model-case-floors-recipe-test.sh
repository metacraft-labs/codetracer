#!/usr/bin/env bash
#
# editor-model-case-floors-recipe-test.sh — `just editor-model-case-floors`
# reads the milestone file its gate reads, and its published-floor comparison
# fails a planted floor BY NAME.
#
# THE DEFECT
# ==========
# The recipe ends with a third equality: the milestones that publish a
# `FLOOR: <n> cases` line in the platform milestone file, keyed by the
# `** PLAT-<n>:` heading above each, must be exactly the `case` labels of
# `ci/test/editor-model-case-floor.sh`, both ways. To find that file it read
# the gate's `SPEC_REL="…"` assignment out of the gate's SOURCE with `sed`.
# That held while the assignment was a literal path. Once the gate spelled it
# `"${SPECS_DIR}/milestones/…"`, so that `CT_SPECS_DIR` can name another
# checkout, `sed` copied that text, which is not a path, and the recipe failed
# on every tree with
#
#     FAIL: the milestone file the gate reads (${SPECS_DIR}/milestones/…) is absent
#
# after every per-milestone gate had run and before the comparison it exists
# for. No planted floor could fail it by name: nothing reached the comparison.
#
# The recipe now ASKS the gate (`editor-model-case-floor.sh --print-spec-path`),
# so the path is resolved once, by the code that reads the file.
#
# WHAT IS ASSERTED
# ================
# The recipe's own body is read out of `justfile` and run the way `just` runs
# a shebang recipe (its two-space indent removed, from the checkout root),
# against the unmodified gate, in a scratch workspace laid out like a real
# one: the checkout, and beside it the specification checkout the gate reads
# by default, whose milestone file publishes a floor for exactly the gate's
# table.
#
#   1. `--print-spec-path` names, as an absolute path and from any directory,
#      the file the gate reads: the sibling's by default, `CT_SPECS_DIR`'s when
#      that is set. It prints that one line and gates nothing.
#   2. On that layout the recipe reaches the comparison and the comparison
#      holds (`floors published: N; entries in the gate's table: N`), and the
#      recipe goes on to its last verdict.
#   3. A planted `** PLAT-99:` heading carrying `FLOOR: 1 cases` fails the
#      recipe by that name, and not on the path.
#   4. `CT_SPECS_DIR` is an override, never a fallback: the recipe reads a
#      planted floor the override holds, and ignores one the sibling holds.
#   5. With no milestone file the recipe fails naming the path the gate reads,
#      resolved: no `${` survives into the message.
#
# WHAT IS NOT RUN
# ===============
# The per-milestone gates compile Nim suites. The scratch checkout carries the
# gate and nothing it compiles, so every gate stops at its first missing input
# and the recipe counts it as it counts any failed milestone, and carries on.
# That is what lets this suite reach the comparison in seconds without Nim.
# The assertions read the comparison's lines and the recipe's last verdict,
# never a gate's own output.
#
# Run: bash ci/test/editor-model-case-floors-recipe-test.sh
# Lane: a step of `lint-bash` (bash, awk, sort, comm, timeout; no Nim, no
# `just`, no specification checkout, no network).

set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
readonly REPO
readonly GATE_REL="ci/test/editor-model-case-floor.sh"
readonly RECIPE="editor-model-case-floors"
readonly SPEC_TAIL="milestones/CodeTracer-Platform.milestones.org"
# Every assertion below that can pass, counted, so a case that silently stops
# asserting fails the suite instead of shrinking it.
readonly EXPECTED_PASSES=19

PASSED=0
FAILED=0
ok() {
	PASSED=$((PASSED + 1))
	echo "ok   $*"
}
bad() {
	FAILED=$((FAILED + 1))
	echo "FAIL $*"
}

work="$(mktemp -d "${TMPDIR:-/tmp}/editor-model-case-floors-recipe.XXXXXX")"
trap 'rm -rf "${work}"' EXIT
mkdir -p "${work}/tmp"

# ---------------------------------------------------------------------------
# The subject: the recipe body, as `just` hands it to its interpreter.
# ---------------------------------------------------------------------------
# The lines after the header up to the next line that starts in column 0, less
# the recipe's two-space indent. The header must be exactly
# `editor-model-case-floors:`, and the body must start with a shebang and hold
# no `{{`: a parameter, a dependency or an interpolation is something this
# reading does not model, so each fails here by name rather than running a body
# `just` would not run.
body="$(awk -v header="${RECIPE}:" '
	$0 == header { inside = 1; next }
	inside && /^[^[:space:]]/ { exit }
	inside { sub(/^  /, ""); print }
' "${REPO}/justfile")"
if [ -z "${body}" ]; then
	bad "justfile has no recipe whose header is exactly '${RECIPE}:'"
	exit 1
fi
if [ "$(head -n 1 <<<"${body}")" != "#!/usr/bin/env bash" ]; then
	bad "${RECIPE} is no longer a bash shebang recipe; this suite runs it as one"
	exit 1
fi
if grep -qF '{{' <<<"${body}"; then
	bad "${RECIPE} interpolates with {{ }}; this suite cannot run it as just would"
	exit 1
fi
printf '%s\n' "${body}" >"${work}/recipe.sh"

# The gate's table, by the definition the recipe compares against: its `case`
# labels. An empty table would make every comparison below vacuous.
mapfile -t table < <(grep -oE '^PLAT-[0-9]+\)$' "${REPO}/${GATE_REL}" | tr -d ')' | sort -u)
n="${#table[@]}"
if [ "${n}" -eq 0 ]; then
	bad "${GATE_REL} has no PLAT-<n>) case labels; nothing to compare"
	exit 1
fi
echo "subject: the ${RECIPE} recipe ($(grep -c . <<<"${body}") lines) and ${GATE_REL} (${n} table entries)"

# ---------------------------------------------------------------------------
# Fixtures.
# ---------------------------------------------------------------------------
# A workspace like a real one: `<ws>/codetracer` holding the gate. Prints the
# checkout root.
new_workspace() { # <name>
	local root="${work}/$1/codetracer"
	mkdir -p "${root}/ci/test"
	cp "${REPO}/${GATE_REL}" "${root}/${GATE_REL}"
	printf '%s\n' "${root}"
}

# A milestone file that publishes a floor for every entry of the gate's table,
# in the shape the recipe keys on, plus a floor for each extra id given.
write_milestones() { # <specification checkout> [extra PLAT ids...]
	local specs="$1" id
	shift
	mkdir -p "${specs}/milestones"
	{
		echo "* Scratch milestones"
		for id in "${table[@]}" "$@"; do
			printf '** %s: scratch milestone\n' "${id}"
			printf '    FLOOR: 1 cases\n'
		done
	} >"${specs}/${SPEC_TAIL}"
}

# Runs the recipe body from the checkout root, as `just` does, with
# CT_SPECS_DIR unset unless the case passes it. Prints the recipe's output and
# returns its status.
run_recipe() { # <checkout root> [VAR=value...]
	local root="$1"
	shift
	(cd "${root}" && env -u CT_SPECS_DIR TMPDIR="${work}/tmp" "$@" \
		timeout 300 bash "${work}/recipe.sh") 2>&1
}

# The comparison's lines, for a failure message: what the recipe said about
# the milestone file and the two sets.
comparison_lines() {
	grep -E 'milestone file the gate reads|floors published|published floor|gate entry with no' <<<"$1" || echo "(no comparison line at all)"
}

absence_re='^FAIL: the milestone file the gate reads \((.*)\) is absent$'
planted_re='^FAIL: a published floor with no gate entry:'
floor_verdict_re='^FAIL: [0-9]+ milestone\(s\) below their published floor$'
balanced="floors published: ${n}; entries in the gate's table: ${n}"

# ---------------------------------------------------------------------------
echo "(1) --print-spec-path names the file the gate reads"
# ---------------------------------------------------------------------------
root="$(new_workspace print)"
sibling="${root}/../codetracer-pm"
override="${work}/print/override specs"
write_milestones "${sibling}"
write_milestones "${override}"
for case_name in sibling override; do
	if [ "${case_name}" = sibling ]; then
		want="${sibling}/${SPEC_TAIL}"
		environment=(-u CT_SPECS_DIR)
	else
		want="${override}/${SPEC_TAIL}"
		environment=(CT_SPECS_DIR="${override}")
	fi
	# From `/`, so the answer cannot lean on the caller's directory.
	printed="$(cd / && env "${environment[@]}" bash "${root}/${GATE_REL}" --print-spec-path 2>&1)"
	status=$?
	if [ "${status}" -eq 0 ] && [ "$(grep -c . <<<"${printed}")" -eq 1 ]; then
		ok "${case_name}: --print-spec-path exits 0 and prints one line, gating nothing"
	else
		bad "${case_name}: --print-spec-path exited ${status} and printed: $(head -n 3 <<<"${printed}")"
	fi
	if [[ ${printed} == /* ]] && [ -f "${printed}" ] && [ "${printed}" -ef "${want}" ]; then
		ok "${case_name}: it is an absolute path to ${want#"${work}"/}, which exists"
	else
		bad "${case_name}: it printed '$(head -n 1 <<<"${printed}")', not an absolute path to ${want}"
	fi
done

# ---------------------------------------------------------------------------
echo "(2) on a real layout the recipe reaches the comparison, and it holds"
# ---------------------------------------------------------------------------
root="$(new_workspace clean)"
write_milestones "${root}/../codetracer-pm"
out="$(run_recipe "${root}")"
status=$?
if grep -qE "${absence_re}" <<<"${out}"; then
	bad "the recipe did not find the milestone file the gate reads: $(grep -E "${absence_re}" <<<"${out}")"
else
	ok "the recipe finds the milestone file the gate reads"
fi
if grep -qxF "${balanced}" <<<"${out}"; then
	ok "the comparison ran over the sibling's file: ${balanced}"
else
	bad "no '${balanced}' line; the recipe said: $(comparison_lines "${out}")"
fi
if grep -qE "${planted_re}|^FAIL: a gate entry with no published floor:" <<<"${out}"; then
	bad "the comparison failed on a milestone file that matches the table: $(comparison_lines "${out}")"
else
	ok "no published floor without a gate entry, and no gate entry without a floor"
fi
# Every gate fails in a checkout with no suites (see the header), so the
# recipe's last verdict is the floor one. Reaching it is the proof that the
# comparison passed rather than stopped the recipe.
last="$(tail -n 1 <<<"${out}")"
if [ "${status}" -eq 1 ] && [[ ${last} =~ ${floor_verdict_re} ]]; then
	ok "the recipe went past the comparison to its floor verdict: ${last}"
else
	bad "the recipe stopped before its floor verdict (exit ${status}): ${last}"
fi

# ---------------------------------------------------------------------------
echo "(3) a planted PLAT-99 floor fails the recipe by name"
# ---------------------------------------------------------------------------
root="$(new_workspace planted)"
write_milestones "${root}/../codetracer-pm" PLAT-99
out="$(run_recipe "${root}")"
status=$?
if [ "${status}" -ne 0 ]; then
	ok "the recipe fails (exit ${status})"
else
	bad "the recipe passed with a published floor the gate has no entry for"
fi
if grep -qw 'PLAT-99' <<<"$(grep -E "${planted_re}" <<<"${out}")"; then
	ok "it names PLAT-99: $(grep -E "${planted_re}" <<<"${out}")"
else
	bad "it does not name PLAT-99; the recipe said: $(comparison_lines "${out}")"
fi
if grep -qE "${absence_re}" <<<"${out}"; then
	bad "it failed on the path, not on the floor: $(grep -E "${absence_re}" <<<"${out}")"
else
	ok "it does not fail on the path"
fi
if grep -qxF "floors published: $((n + 1)); entries in the gate's table: ${n}" <<<"${out}"; then
	ok "it counted the planted floor: $((n + 1)) published, ${n} gated"
else
	bad "no 'floors published: $((n + 1)); entries in the gate's table: ${n}' line: $(comparison_lines "${out}")"
fi
if grep -q 'below their published floor' <<<"${out}"; then
	bad "the recipe went on past a failed comparison"
else
	ok "the planted floor stops the recipe at the comparison"
fi

# ---------------------------------------------------------------------------
echo "(4) CT_SPECS_DIR is an override, never a fallback"
# ---------------------------------------------------------------------------
root="$(new_workspace override-planted)"
write_milestones "${root}/../codetracer-pm"
write_milestones "${work}/override-planted/override specs" PLAT-99
out="$(run_recipe "${root}" CT_SPECS_DIR="${work}/override-planted/override specs")"
if grep -qw 'PLAT-99' <<<"$(grep -E "${planted_re}" <<<"${out}")"; then
	ok "a floor planted in the override fails the recipe by name"
else
	bad "the recipe did not read the override's planted floor: $(comparison_lines "${out}")"
fi
if grep -qE "${absence_re}" <<<"${out}"; then
	bad "the recipe did not find the override's milestone file: $(grep -E "${absence_re}" <<<"${out}")"
else
	ok "the recipe finds the override's milestone file"
fi
root="$(new_workspace sibling-planted)"
write_milestones "${root}/../codetracer-pm" PLAT-99
write_milestones "${work}/sibling-planted/override specs"
out="$(run_recipe "${root}" CT_SPECS_DIR="${work}/sibling-planted/override specs")"
if grep -qxF "${balanced}" <<<"${out}" && ! grep -qE "${planted_re}" <<<"${out}"; then
	ok "a floor planted in the sibling is not read while the override is set"
else
	bad "the recipe read the sibling while CT_SPECS_DIR named another checkout: $(comparison_lines "${out}")"
fi

# ---------------------------------------------------------------------------
echo "(5) with no milestone file the recipe names the path the gate reads"
# ---------------------------------------------------------------------------
root="$(new_workspace absent)"
out="$(run_recipe "${root}")"
status=$?
line="$(grep -E "${absence_re}" <<<"${out}" | head -n 1)"
named=""
if [[ ${line} =~ ${absence_re} ]]; then
	named="${BASH_REMATCH[1]}"
fi
if [ "${status}" -ne 0 ] && [ -n "${line}" ]; then
	ok "the recipe fails by name: ${line}"
else
	bad "no absence line (exit ${status}): $(comparison_lines "${out}")"
fi
case "${named}" in
*'$'*) bad "the path it names is unexpanded: ${named}" ;;
/*) ok "the path it names is absolute and expanded" ;;
*) bad "the path it names is not absolute: '${named}'" ;;
esac
# The named path is the sibling's file: create that file and compare.
write_milestones "${root}/../codetracer-pm"
if [ -n "${named}" ] && [ "${named}" -ef "${root}/../codetracer-pm/${SPEC_TAIL}" ]; then
	ok "the path it names is the sibling checkout's milestone file"
else
	bad "the path it names ('${named}') is not ${root}/../codetracer-pm/${SPEC_TAIL}"
fi

echo ""
echo "editor-model-case-floors-recipe: ${PASSED} passed, ${FAILED} failed (expected ${EXPECTED_PASSES} passes)"
if [ "${FAILED}" -ne 0 ]; then
	exit 1
fi
if [ "${PASSED}" -ne "${EXPECTED_PASSES}" ]; then
	echo "FAIL: ${PASSED} assertions passed and ${EXPECTED_PASSES} were expected;"
	echo "      a case that stops asserting must not shrink this suite silently."
	exit 1
fi
