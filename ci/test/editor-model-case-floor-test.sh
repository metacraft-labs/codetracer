#!/usr/bin/env bash
#
# editor-model-case-floor-test.sh — contract suite for WHERE
# ci/test/editor-model-case-floor.sh finds a milestone's `FLOOR:` line.
#
# WHY THIS EXISTS
# ---------------
# The floor is published in CodeTracer-Platform.milestones.org and read at run
# time. When that file outgrows the specification repository's file-size
# limit, completed milestones move, byte for byte, into
# CodeTracer-Platform.archive-<n>.org files beside it, leaving a pointer line.
# A gate that reads only the milestone file then fails on every moved
# milestone. The rule is now:
#
#   * the section is looked up in the milestone file AND every archive;
#   * found in exactly one file: its FLOOR is read from there;
#   * found in none: FAIL, "no section ... begins with" (as before the split);
#   * found in two: FAIL, never a silent pick between them.
#
# HERMETIC. CT_SPECS_DIR points at fixture trees in a scratch directory, and
# EDITOR_FLOOR_READ_ONLY=1 stops the script after it reads the floor, before
# any suite is compiled: no nim, no sibling checkout. That mode exits 3, so
# every case below also proves a read-only run is never counted as a pass.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/editor-floor-test.XXXXXX")" || exit 1
trap 'rm -rf "${scratch}"' EXIT

passes=0
failures=0
t_pass() {
	passes=$((passes + 1))
	echo "  ok   $1"
}
t_fail() {
	failures=$((failures + 1))
	echo "  FAIL $1" >&2
}

# section ID HEADING FLOOR — one milestone section as the milestone file
# spells it.
section() {
	printf '** %s: %s\n   :PROPERTIES:\n   :status: completed\n   :END:\n\n' "$1" "$2"
	printf '   Body text.\n\n   FLOOR: %s cases\n\n' "$3"
}

# tree NAME — an empty specification tree; prints its directory.
tree() {
	mkdir -p "${scratch}/$1/milestones"
	echo "${scratch}/$1"
}

Plan=milestones/CodeTracer-Platform.milestones.org
Heading="The text store decision"

# run DIR [MILESTONE] — the real script against DIR, read-only; sets
# `out` and `rc`.
run() {
	out="$(cd "${repo_root}" && CT_SPECS_DIR="$1" EDITOR_FLOOR_READ_ONLY=1 \
		bash ci/test/editor-model-case-floor.sh "${2:-PLAT-24}" 2>&1)"
	rc=$?
}

# expect NAME RC PATTERN... — the last run exited RC and printed every PATTERN.
expect() {
	local name="$1" want="$2" pattern ok=1
	shift 2
	[ "${rc}" -eq "${want}" ] || ok=0
	for pattern in "$@"; do
		grep -qF -- "${pattern}" <<<"${out}" || ok=0
	done
	if [ "${ok}" -eq 1 ]; then
		t_pass "${name}"
	else
		t_fail "${name} (exit ${rc}, wanted ${want} and '$*'):"
		while IFS= read -r line; do
			echo "         ${line}" >&2
		done <<<"${out}"
	fi
}

echo "editor-model-case-floor.sh: where the FLOOR is read from"

# 1. Before any split: only the milestone file, holding the section.
d="$(tree before)"
{
	printf '* Milestones\n\n'
	section PLAT-23 "Something else" 99
	section PLAT-24 "${Heading}" 41
	section PLAT-25 "The edit algebra" 52
} >"${d}/${Plan}"
run "${d}"
expect "before a split, the floor is read from the milestone file" 3 \
	"FLOOR, read from ${d}/${Plan}: 41 cases"
expect "a read-only run exits 3, never 0" 3 "READ ONLY:"

# 2. After a split: a pointer line in the milestone file, the section in the
#    second of two archives.
d="$(tree after)"
{
	printf '* Milestones\n\n'
	printf '   PLAT-24 is completed; its section, unchanged, is in [[file:CodeTracer-Platform.archive-2.org]].\n'
	section PLAT-26 "Selections as the primitive" 7
} >"${d}/${Plan}"
section PLAT-23 "Something else" 99 >"${d}/milestones/CodeTracer-Platform.archive-1.org"
{
	section PLAT-24 "${Heading}" 41
	section PLAT-25 "The edit algebra" 52
} >"${d}/milestones/CodeTracer-Platform.archive-2.org"
run "${d}"
expect "after a split, the floor is read from the archive holding it" 3 \
	"FLOOR, read from ${d}/milestones/CodeTracer-Platform.archive-2.org: 41 cases"
run "${d}" PLAT-26
expect "after a split, a section left in the milestone file is still read" 3 \
	"FLOOR, read from ${d}/${Plan}: 7 cases"

# 3. Negative control: the milestone is in no file.
d="$(tree missing)"
section PLAT-23 "Something else" 99 >"${d}/${Plan}"
section PLAT-25 "The edit algebra" 52 >"${d}/milestones/CodeTracer-Platform.archive-1.org"
run "${d}"
expect "a milestone in no file fails by name" 1 \
	"FAIL: no section in ${d}/${Plan} or its archives begins with:"

# 4. The same section in the milestone file and an archive: never a pick.
d="$(tree duplicate)"
section PLAT-24 "${Heading}" 41 >"${d}/${Plan}"
section PLAT-24 "${Heading}" 40 >"${d}/milestones/CodeTracer-Platform.archive-1.org"
run "${d}"
expect "a section in two files fails" 1 "FAIL: 2 files hold a section beginning with:" \
	"      ${d}/${Plan}" \
	"      ${d}/milestones/CodeTracer-Platform.archive-1.org"

# 5. The same section in two archives.
d="$(tree duplicate-archives)"
section PLAT-23 "Something else" 99 >"${d}/${Plan}"
section PLAT-24 "${Heading}" 41 >"${d}/milestones/CodeTracer-Platform.archive-1.org"
section PLAT-24 "${Heading}" 41 >"${d}/milestones/CodeTracer-Platform.archive-2.org"
run "${d}"
expect "a section in two archives fails, even when they agree" 1 \
	"FAIL: 2 files hold a section beginning with:" \
	"      ${d}/milestones/CodeTracer-Platform.archive-1.org" \
	"      ${d}/milestones/CodeTracer-Platform.archive-2.org"

# 6. The one-FLOOR-line rule still holds for a section read from an archive.
d="$(tree two-floors)"
section PLAT-23 "Something else" 99 >"${d}/${Plan}"
{
	section PLAT-24 "${Heading}" 41
	printf '   FLOOR: 12 cases\n\n'
} >"${d}/milestones/CodeTracer-Platform.archive-1.org"
run "${d}"
expect "an archived section with two FLOOR lines fails" 1 \
	"FAIL: PLAT-24's section holds 2 FLOOR lines, expected exactly 1."

# 7. No milestone file at all: still fails by name, archives or not.
d="$(tree no-plan)"
section PLAT-24 "${Heading}" 41 >"${d}/milestones/CodeTracer-Platform.archive-1.org"
run "${d}"
expect "a missing milestone file fails by name" 1 \
	"FAIL: the milestone file is not here: ${d}/${Plan}"

echo "${passes} passed, ${failures} failed"
[ "${failures}" -eq 0 ]
