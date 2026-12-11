#!/usr/bin/env bash
#
# mutation-control-drift-test.sh — does mutation-control-drift.sh bite?
#
# The convention `ci/lint/nim.sh` states for every guard it runs: "a guard that
# has only ever been watched printing OK is not evidence. It drives the guard
# against synthetic trees and asserts each of its checks fires by name."
#
# So every arm below builds a SYNTHETIC git repository — three control files,
# the subjects they digest, the harnesses that own them and a ledger — and runs
# the REAL gate against it with `--root`. Nothing in the real tree is mutated:
# the real tree's subjects are the product's sources, other work edits them
# concurrently, and an in-place edit-and-restore of a digested subject is the
# exact act the gate exists to report.
#
# What the gate is for (codetracer-pm Verification-Harness-Traps §39c): 30 of
# the 49 control files were stale on `agents` on 2026-10-21, and each stale
# entry is a commit that edited a digested subject without being told which
# harness it had just disabled. The arm that matters most is therefore KEY
# SCENARIO below — one edit to a subject two harnesses digest, and the gate
# naming both harnesses.
#
# Every failure class the gate has is an arm here, and each is asserted BY NAME
# (`NEW DRIFT`, `MOVED AGAIN`, `PAID`, ...), not by "it went red": a gate that
# goes red for the wrong reason would pass a weaker suite.
#
# Run:  bash ci/test/mutation-control-drift-test.sh
# Exit: 0 every arm killed by its own rule, 1 otherwise.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
guard="${repo_root}/ci/test/mutation-control-drift.sh"
LEDGER_REL="ci/test/mutation-control-drift.known-stale.txt"

checks=0
failures=0
ok() {
	checks=$((checks + 1))
	printf '  [OK]     %s\n' "$*"
}
bad() {
	checks=$((checks + 1))
	failures=$((failures + 1))
	printf '  [FAILED] %s\n' "$*"
}

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

ZEROS="0000000000000000000000000000000000000000000000000000000000000000"
C1="src/a/plat1-alpha-mutation-control.sha256"
C2="src/b/plat2-beta-mutation-control.sha256"
C3="src/c/plat3-orphan-mutation-control.sha256"
H1="src/a/run-plat1-alpha-mutations.py"
H2="src/b/run-plat2-beta-mutations.py"

sha() { sha256sum "$1" | cut -d' ' -f1; }

# The tree every arm starts from. Each part is there because some arm needs it
# to be able to fail:
#
#   * C1 and C2 both digest `justfile`, so one edit owes two harnesses (KEY
#     SCENARIO);
#   * C1 carries a comment line holding a WRONG digest-shaped token, a blank
#     line, and three sibling entries with wrong digests in the three spellings
#     the real tree uses (`isonim-gpui/…`, `../<repo>/…`, `<repo>:…`). None of
#     them may be graded, so the control being green is itself the assertion;
#   * C3 has no harness naming it, and `src/c/` holds a harness that names a
#     DIFFERENT control file — so the gate must look the harness up by the
#     control file's name, not by the directory it sits in.
stage() {
	local d="$1"
	rm -rf "${d}"
	mkdir -p "${d}/src/a" "${d}/src/b" "${d}/src/c" "${d}/ci/test"
	printf 'proc one*() = discard\n' >"${d}/src/a/subj1.nim"
	printf 'proc two*() = discard\n' >"${d}/src/a/subj2.nim"
	printf 'proc three*() = discard\n' >"${d}/src/b/subj3.nim"
	printf 'proc four*() = discard\n' >"${d}/src/c/subj4.nim"
	printf 'build:\n  echo build\n' >"${d}/justfile"
	printf 'CONTROL_HASHES = HERE / "%s"\n' "$(basename "${C1}")" >"${d}/${H1}"
	printf 'CONTROL_HASHES = HERE / "%s"\n' "$(basename "${C2}")" >"${d}/${H2}"
	printf 'CONTROL_HASHES = HERE / "plat3-other-mutation-control-v2.sha256"\n' \
		>"${d}/src/c/run-plat3-other-mutations.py"
	{
		printf '# Control digests for run-plat1-alpha-mutations.py.\n'
		printf '#\n'
		printf '# A prose line holding a digest-shaped token is prose, not an entry:\n'
		printf '# %s  src/a/subj1.nim\n' "${ZEROS}"
		printf '%s  src/a/subj1.nim\n' "$(sha "${d}/src/a/subj1.nim")"
		printf '%s  src/a/subj2.nim\n' "$(sha "${d}/src/a/subj2.nim")"
		printf '\n'
		printf '%s  justfile\n' "$(sha "${d}/justfile")"
		printf '%s  isonim-gpui/src/isonim_gpui/renderer.nim\n' "${ZEROS}"
		printf '%s  ../isonim/src/isonim/core/boundary_meter.nim\n' "${ZEROS}"
		printf '%s  specs:spec/GUI/CUA-Keymap.md\n' "${ZEROS}"
	} >"${d}/${C1}"
	{
		printf '%s  src/b/subj3.nim\n' "$(sha "${d}/src/b/subj3.nim")"
		printf '%s  justfile\n' "$(sha "${d}/justfile")"
	} >"${d}/${C2}"
	printf '%s  src/c/subj4.nim\n' "$(sha "${d}/src/c/subj4.nim")" >"${d}/${C3}"
	printf '# synthetic ledger header\n#\n# <control>\t<subject>\t<recorded>\t<current>\n\n' \
		>"${d}/${LEDGER_REL}"
	git -C "${d}" init -q
	git -C "${d}" add -A
}

# The synthetic tree has 3 control files; the real one has 49 and the gate's
# default floor is far above 3. Arm FLOOR runs without this override.
#
# Every run ends with a `GUARD-EXIT: <rc>` line, and expect_red / expect_green
# assert it: ci/lint/nim.sh judges the gate by its EXIT STATUS, so a gate that
# printed FAILED and exited 0 would be green in CI while every text match here
# still held.
run_guard() {
	bash "${guard}" --root "$1" --min-controls=1 2>&1
	echo "GUARD-EXIT: $?"
}
# The same, with the gate's default floor (no --min-controls override).
run_guard_default() {
	bash "${guard}" --root "$1" 2>&1
	echo "GUARD-EXIT: $?"
}

# `ledger_line CONTROL SUBJECT` — the exact line the gate must tell a developer
# to add, computed here independently from the arm's tree.
ledger_line() {
	local d="$1" control="$2" subject="$3" recorded current
	recorded="$(awk -v p="${subject}" '$1 ~ /^[0-9a-f]{64}$/ && $2 == p { print $1 }' "${d}/${control}")"
	if [ -f "${d}/${subject}" ]; then current="$(sha "${d}/${subject}")"; else current="absent"; fi
	printf '%s\t%s\t%s\t%s' "${control}" "${subject}" "${recorded}" "${current}"
}

# EVERY MATCH BELOW IS A HERE-STRING, NOT `printf | grep -q` — the reason is in
# ci/test/grep-q-pipefail-gate.sh: under pipefail, a pipe into `grep -q` can
# report a present match as absent, which here would read as a SURVIVED arm.
expect_red() {
	local name="$1" out="$2" needle
	shift 2
	if grep -q 'RESULT: OK' <<<"${out}"; then
		bad "${name}: SURVIVED — the gate is green with the defect in place"
		return
	fi
	if ! grep -qx 'GUARD-EXIT: 1' <<<"${out}"; then
		bad "${name}: SURVIVED — the gate printed a failure but did not exit 1 ($(grep '^GUARD-EXIT:' <<<"${out}"))"
		return
	fi
	for needle in "$@"; do
		if ! grep -qF -- "${needle}" <<<"${out}"; then
			bad "${name}: went red, but did not say: ${needle}"
			grep -E '\[FAILED\]|RESULT' <<<"${out}" | head -4 | sed 's/^/           /'
			return
		fi
	done
	ok "${name}: killed, by name"
}
expect_green() {
	local name="$1" out="$2" needle
	shift 2
	if ! grep -q 'RESULT: OK' <<<"${out}" || ! grep -qx 'GUARD-EXIT: 0' <<<"${out}"; then
		bad "${name}: the gate is red on a tree it must accept"
		grep -E '\[FAILED\]|RESULT|^GUARD-EXIT' <<<"${out}" | head -5 | sed 's/^/           /'
		return
	fi
	for needle in "$@"; do
		if ! grep -qF -- "${needle}" <<<"${out}"; then
			bad "${name}: green, but did not say: ${needle}"
			grep -E 'RESULT' <<<"${out}" | sed 's/^/           /'
			return
		fi
	done
	ok "${name}"
}

echo "=== mutation-control-drift selftest — one arm per failure class ==="
echo

if [ ! -f "${guard}" ]; then
	bad "the gate ${guard#"${repo_root}"/} does not exist — nothing to test"
	echo
	echo "${checks} check(s), ${failures} failure(s)"
	echo "RESULT: FAILED"
	exit 1
fi

# ---------------------------------------------------------------------------
# THE CONTROL. Without a green baseline every red below is unattributable. It
# is also the comment and sibling arm: C1 carries a wrong digest on a `#` line
# and on three sibling entries, so a gate that graded any of them is red here.
# ---------------------------------------------------------------------------
B="${work}/base"
stage "${B}"
base_out="$(run_guard "${B}")"
expect_green "CONTROL: a current tree is green; comment lines and sibling entries are not graded" \
	"${base_out}" \
	"3 control file(s), 6 in-repo entries, 0 stale-and-ledgered over 0 control file(s), 3 sibling entries not assessed"
if [ "${failures}" -gt 0 ]; then
	printf '%s\n' "${base_out}" | sed 's/^/           /'
	echo
	echo "${checks} check(s), ${failures} failure(s)"
	echo "RESULT: FAILED — the control is red, so no arm below can demonstrate anything"
	exit 1
fi
echo

A="${work}/arm"

# --- NEW DRIFT --------------------------------------------------------------
stage "${A}"
printf '# edited\n' >>"${A}/src/a/subj1.nim"
expect_red "NEW DRIFT: a digested subject is edited and no ledger line names it" \
	"$(run_guard "${A}")" \
	"NEW DRIFT" "control: ${C1}" "harness: ${H1}" "subject: src/a/subj1.nim" \
	"$(ledger_line "${A}" "${C1}" src/a/subj1.nim)"

# --- KEY SCENARIO -----------------------------------------------------------
# The issue's own case: a change edits a subject and must see WHICH HARNESSES it
# leaves owing a re-grade. `justfile` is digested by two controls, so both
# harnesses must be named, each with the line that records its debt.
stage "${A}"
printf 'test:\n  echo test\n' >>"${A}/justfile"
expect_red "KEY SCENARIO: one edit to a subject two harnesses digest names BOTH harnesses" \
	"$(run_guard "${A}")" \
	"harness: ${H1}" "harness: ${H2}" \
	"$(ledger_line "${A}" "${C1}" justfile)" \
	"$(ledger_line "${A}" "${C2}" justfile)" \
	"2 new drift"

# --- NEW DRIFT, no harness --------------------------------------------------
stage "${A}"
printf '# edited\n' >>"${A}/src/c/subj4.nim"
expect_red "NEW DRIFT on a control no harness names: the gate says there is none" \
	"$(run_guard "${A}")" \
	"NEW DRIFT" "control: ${C3}" "no run-*-mutations.py in src/c names this control file"

# --- NEW DRIFT, a harness without the `plat` prefix ---------------------------
# Not every harness is a `run-plat*`: `run-hsf-sdk-mutations.py` and
# `run-build-residuals-mutations.py` own control files too. The gate must name
# them, not report the control file as having no harness. Staged in this arm
# only, so the counts the other arms assert are unchanged.
stage "${A}"
mkdir -p "${A}/src/d"
printf 'proc five*() = discard\n' >"${A}/src/d/subj5.nim"
printf 'CONTROL_HASHES = HERE / "hsf1-alpha-mutation-control.sha256"\n' \
	>"${A}/src/d/run-hsf1-alpha-mutations.py"
printf '%s  src/d/subj5.nim\n' "$(sha "${A}/src/d/subj5.nim")" \
	>"${A}/src/d/hsf1-alpha-mutation-control.sha256"
git -C "${A}" add -A
printf '# edited\n' >>"${A}/src/d/subj5.nim"
expect_red "NEW DRIFT on a control owned by a non-plat harness names that harness" \
	"$(run_guard "${A}")" \
	"NEW DRIFT" "control: src/d/hsf1-alpha-mutation-control.sha256" \
	"harness: src/d/run-hsf1-alpha-mutations.py" \
	"$(ledger_line "${A}" src/d/hsf1-alpha-mutation-control.sha256 src/d/subj5.nim)"

# --- NEW DRIFT, a harness that builds its control file's name ----------------
# The plat71 harnesses never spell their control file: they pass a stem to
# plat71_mutation_engine.py, which opens `<stem>-mutation-control.sha256`. Their
# file name is the link, `run-<stem>-mutations.py`, so the gate must name them
# by it. The orphan arm above keeps a same-directory harness whose stem differs
# from being taken for the owner.
stage "${A}"
mkdir -p "${A}/src/d"
printf 'proc six*() = discard\n' >"${A}/src/d/subj6.nim"
printf 'HARNESS = Harness("plat9-built", HERE)\n' \
	>"${A}/src/d/run-plat9-built-mutations.py"
printf '%s  src/d/subj6.nim\n' "$(sha "${A}/src/d/subj6.nim")" \
	>"${A}/src/d/plat9-built-mutation-control.sha256"
git -C "${A}" add -A
printf '# edited\n' >>"${A}/src/d/subj6.nim"
expect_red "NEW DRIFT on a control whose harness builds its name names that harness" \
	"$(run_guard "${A}")" \
	"NEW DRIFT" "control: src/d/plat9-built-mutation-control.sha256" \
	"harness: src/d/run-plat9-built-mutations.py" \
	"$(ledger_line "${A}" src/d/plat9-built-mutation-control.sha256 src/d/subj6.nim)"

# --- NEW DRIFT, subject absent ----------------------------------------------
stage "${A}"
rm "${A}/src/b/subj3.nim"
expect_red "NEW DRIFT: an in-repo entry whose file no longer exists" \
	"$(run_guard "${A}")" \
	"NEW DRIFT" "harness: ${H2}" "$(ledger_line "${A}" "${C2}" src/b/subj3.nim)"

# --- NEW DRIFT, top-level subject deleted -----------------------------------
# `git rm justfile` leaves no tracked path whose first component is `justfile`.
# A gate that classified siblings by "first component not tracked" alone would
# then count both entries as NOT ASSESSED and pass.
stage "${A}"
git -C "${A}" rm -qf -- justfile
expect_red "NEW DRIFT: a top-level subject is deleted from the index, not misread as a sibling" \
	"$(run_guard "${A}")" \
	"harness: ${H1}" "harness: ${H2}" \
	"$(ledger_line "${A}" "${C1}" justfile)" \
	"$(ledger_line "${A}" "${C2}" justfile)" \
	"2 new drift"

# --- LEDGERED ---------------------------------------------------------------
stage "${A}"
printf '# edited\n' >>"${A}/src/a/subj1.nim"
printf '%s\n' "$(ledger_line "${A}" "${C1}" src/a/subj1.nim)" >>"${A}/${LEDGER_REL}"
expect_green "LEDGERED: a stale entry with an exact ledger line is accepted and counted" \
	"$(run_guard "${A}")" \
	"3 control file(s), 6 in-repo entries, 1 stale-and-ledgered over 1 control file(s), 3 sibling entries not assessed"

# --- MOVED AGAIN ------------------------------------------------------------
# Same tree as LEDGERED, then the already-stale subject is edited once more.
first="$(ledger_line "${A}" "${C1}" src/a/subj1.nim)"
printf '# edited again\n' >>"${A}/src/a/subj1.nim"
expect_red "MOVED AGAIN: a ledgered subject is edited again" \
	"$(run_guard "${A}")" \
	"MOVED AGAIN" "harness: ${H1}" "subject: src/a/subj1.nim" \
	"${first}" "$(ledger_line "${A}" "${C1}" src/a/subj1.nim)"

# --- NEEDLES: a stale control's arm that lost its needle ---------------------
# Step 7 (ci/lib/needle_gate.py) runs the harness's `--needle-scan` for every
# control with a stale subject. The synthetic harness says what a real one says
# when the line its arm named is gone.
NEEDLE_LEDGER_REL="ci/test/mutation-needle-drift.known-lost.txt"
stage "${A}"
cat >"${A}/${H1}" <<'PY'
import sys
# CONTROL_HASHES = HERE / "plat1-alpha-mutation-control.sha256"
if "--needle-scan" in sys.argv:
    print("  NEEDLE FAIL X1: 0 occurrence(s) in src/a/subj1.nim")
    print("needle scan: 1 arm(s), FAILED")
    sys.exit(1)
PY
git -C "${A}" add -A
printf '# edited\n' >>"${A}/src/a/subj1.nim"
printf '%s\n' "$(ledger_line "${A}" "${C1}" src/a/subj1.nim)" >>"${A}/${LEDGER_REL}"
expect_red "NEEDLE LOST: a stale control's arm points at nothing and no line owns it" \
	"$(run_guard "${A}")" \
	"LOST NEEDLE  ${C1}  arm X1" "$(printf '%s\t%s' "${C1}" X1)"
printf '%s\t%s\n' "${C1}" X1 >"${A}/${NEEDLE_LEDGER_REL}"
expect_green "NEEDLE LEDGERED: the lost needle's re-aim is ledgered" \
	"$(run_guard "${A}")" "1 lost needle(s), all ledgered"
cat >"${A}/${H1}" <<'PY'
import sys
# CONTROL_HASHES = HERE / "plat1-alpha-mutation-control.sha256"
if "--needle-scan" in sys.argv:
    print("needle scan: 1 arm(s), every find occurs exactly once")
PY
expect_red "NEEDLE RE-AIMED: a ledgered arm finds its needle again and the line stays" \
	"$(run_guard "${A}")" "RE-AIMED  ${C1}  arm X1"

# --- NEEDLES: an arm whose id has no digit -----------------------------------
# Arm ids are the harness's own names, and not every harness numbers them:
# run-hsf-sdk-mutations.py's are J, R, L, G, H, SE and CK beside F1 and VD2.
# A gate that only knew ids with a digit read "SE   AMBIGUOUS  2 occurrence(s)"
# as no arm at all: SE's needle went ambiguous, the scan said so, the gate
# passed, and no line of the needle ledger ever owned the re-aim. The scan's
# own lines are printed here as that harness prints them, ok lines included,
# so the gate must name SE and nothing else.
stage "${A}"
cat >"${A}/${H1}" <<'PY'
import sys
# CONTROL_HASHES = HERE / "plat1-alpha-mutation-control.sha256"
if "--needle-scan" in sys.argv:
    print("CK   ok         1 occurrence(s) in src/a/subj1.nim")
    print("SE   AMBIGUOUS  2 occurrence(s) in src/a/subj1.nim")
    print("J    LOST       0 occurrence(s) in src/a/subj2.nim")
    print("")
    print("2 problems")
    sys.exit(1)
PY
git -C "${A}" add -A
printf '# edited\n' >>"${A}/src/a/subj1.nim"
printf '%s\n' "$(ledger_line "${A}" "${C1}" src/a/subj1.nim)" >>"${A}/${LEDGER_REL}"
out="$(run_guard "${A}")"
expect_red "NEEDLE AMBIGUOUS, NO DIGIT: an arm named without a number is seen and owed" \
	"${out}" \
	"LOST NEEDLE  ${C1}  arm SE" "$(printf '%s\t%s' "${C1}" SE)" \
	"LOST NEEDLE  ${C1}  arm J" "$(printf '%s\t%s' "${C1}" J)"
if [[ ${out} == *"arm CK"* ]]; then
	bad "NEEDLE AMBIGUOUS, NO DIGIT: an arm whose needle is found (CK) is reported lost"
else
	ok "NEEDLE AMBIGUOUS, NO DIGIT: an arm whose needle is found (CK) is not reported"
fi
printf '%s\t%s\n%s\t%s\n' "${C1}" SE "${C1}" J >"${A}/${NEEDLE_LEDGER_REL}"
expect_green "NEEDLE AMBIGUOUS, NO DIGIT: the two re-aims ledgered" \
	"$(run_guard "${A}")" "2 lost needle(s), all ledgered"

# --- PAID: restored ---------------------------------------------------------
# The ledger line is from an edit that has since been reverted: the entry is
# current again, and the line must go.
stage "${A}"
printf '# edited\n' >>"${A}/src/a/subj1.nim"
paid="$(ledger_line "${A}" "${C1}" src/a/subj1.nim)"
printf '%s\n' "${paid}" >>"${A}/${LEDGER_REL}"
git -C "${A}" checkout -q -- src/a/subj1.nim 2>/dev/null ||
	printf 'proc one*() = discard\n' >"${A}/src/a/subj1.nim"
expect_red "PAID: a ledger line for an entry that is current again" \
	"$(run_guard "${A}")" \
	"PAID" "harness: ${H1}" "${paid}"

# --- PAID: no such control file ---------------------------------------------
stage "${A}"
gone="$(printf 'src/a/plat9-gone-mutation-control.sha256\tsrc/a/subj1.nim\t%s\t%s' "${ZEROS}" "${ZEROS}")"
printf '%s\n' "${gone}" >>"${A}/${LEDGER_REL}"
expect_red "PAID: a ledger line naming a control file that is not tracked" \
	"$(run_guard "${A}")" "PAID" "${gone}"

# --- PAID: no such entry ----------------------------------------------------
stage "${A}"
gone="$(printf '%s\tsrc/a/never.nim\t%s\t%s' "${C1}" "${ZEROS}" "${ZEROS}")"
printf '%s\n' "${gone}" >>"${A}/${LEDGER_REL}"
expect_red "PAID: a ledger line naming an entry its control file does not have" \
	"$(run_guard "${A}")" "PAID" "${gone}"

# --- PAID: a sibling entry --------------------------------------------------
# The gate does not grade sibling entries, so a ledger line for one records a
# debt the gate cannot see paid. It is refused rather than carried forever.
stage "${A}"
gone="$(printf '%s\tisonim-gpui/src/isonim_gpui/renderer.nim\t%s\t%s' "${C1}" "${ZEROS}" "${ZEROS}")"
printf '%s\n' "${gone}" >>"${A}/${LEDGER_REL}"
expect_red "PAID: a ledger line naming a sibling entry, which the gate does not assess" \
	"$(run_guard "${A}")" "PAID" "${gone}"

# --- MALFORMED --------------------------------------------------------------
stage "${A}"
printf '%s\tsrc/a/subj1.nim\t%s\n' "${C1}" "${ZEROS}" >>"${A}/${LEDGER_REL}"
expect_red "MALFORMED: a ledger line with three fields" \
	"$(run_guard "${A}")" "MALFORMED LEDGER LINE"

stage "${A}"
printf '%s\tsrc/a/subj1.nim\tnot-a-digest\t%s\n' "${C1}" "${ZEROS}" >>"${A}/${LEDGER_REL}"
expect_red "MALFORMED: a ledger line whose recorded digest is not 64 hex digits" \
	"$(run_guard "${A}")" "MALFORMED LEDGER LINE"

# --- DUPLICATE --------------------------------------------------------------
stage "${A}"
printf '# edited\n' >>"${A}/src/a/subj1.nim"
dup="$(ledger_line "${A}" "${C1}" src/a/subj1.nim)"
printf '%s\n%s\n' "${dup}" "${dup}" >>"${A}/${LEDGER_REL}"
expect_red "DUPLICATE: the same entry ledgered twice" \
	"$(run_guard "${A}")" "DUPLICATE LEDGER LINE"

# --- UNPARSEABLE CONTROL LINE -----------------------------------------------
# A line that is neither prose nor a digest line would be silently skipped,
# and an entry a typo hides is an entry nothing grades.
stage "${A}"
printf 'deadbeef  src/a/subj1.nim\n' >>"${A}/${C1}"
expect_red "UNPARSEABLE: a control line that is neither '#', blank, nor '<sha256>  <path>'" \
	"$(run_guard "${A}")" "UNPARSEABLE CONTROL LINE" "${C1}"

# --- EMPTY DISCOVERY --------------------------------------------------------
stage "${A}"
git -C "${A}" rm -q --cached -- "${C1}" "${C2}" "${C3}"
expect_red "EMPTY: no tracked control file is a failure, not a clean tree" \
	"$(run_guard "${A}")" "found only 0 control file(s)"

# --- FLOOR ------------------------------------------------------------------
# The real invocation passes no override, and the default floor must reject a
# tree with three: a discovery that quietly lost most of its files would
# otherwise grade the rest and pass.
expect_red "FLOOR: the default floor rejects a tree with three control files" \
	"$(run_guard_default "${B}")" "found only 3 control file(s)"

# --- DISCOVERY IS BY TRACKED FILE -------------------------------------------
stage "${A}"
mkdir -p "${A}/src/d"
printf '%s  src/a/subj1.nim\n' "${ZEROS}" >"${A}/src/d/plat4-scratch-mutation-control.sha256"
expect_green "UNTRACKED: an untracked control file is not read" \
	"$(run_guard "${A}")" "3 control file(s)"

# --- VIEWS -----------------------------------------------------------------
# A `<path>#<view>` entry digests the part of a shared file a harness's suites
# read (ci/lib/mutation_views.py), so an unrelated edit to that file (a sibling
# pin bump in the CI workflow) owes nothing, and an edit inside the part the
# suite reads is drift like any other. The workflow below is shaped like the
# real one: a pin elsewhere in the file, and the two collaboration steps.
VIEWS_PY="${repo_root}/ci/lib/mutation_views.py"
WF=".github/workflows/codetracer.yml"
VIEW="plat33-collab-lanes"
stage_views() {
	local d="$1"
	stage "${d}"
	mkdir -p "${d}/.github/workflows"
	cat >"${d}/${WF}" <<'YAML'
env:
  CODETRACER_NATIVE_RECORDER_REV: 8a79c040e7a2a1d1f0c4b8a5e6d7c8b9a0f1e2d3
jobs:
  viewmodel-tests:
    steps:
      # More than the suite's 400-character window lies between the pin and
      # the first collaboration step, as it does in the real workflow, so the
      # pin is outside the part the suite reads.
      - name: Run the ViewModel unit suites
        if: ${{ !cancelled() }}
        run: just test-vm-unit
      - name: Run the ViewModel integration suites
        if: ${{ !cancelled() }}
        run: just test-vm-integration
      - name: Run the ViewModel property suites
        if: ${{ !cancelled() }}
        run: just test-vm-properties
      - name: Run the ViewModel soak suites
        if: ${{ !cancelled() }}
        run: just test-vm-soak
      - name: Run the collaboration ViewModel unit suites
        if: ${{ !cancelled() }}
        run: just test-vm-collab-units
      - name: Run the collaboration integration and soak suites
        if: ${{ !cancelled() }}
        run: just test-vm-collab-integration
YAML
	printf '%s  %s#%s\n' "$(python3 "${VIEWS_PY}" --sha256 "${d}/${WF}" "${VIEW}")" "${WF}" "${VIEW}" \
		>>"${d}/${C2}"
	git -C "${d}" add -A
}

stage_views "${A}"
expect_green "VIEWS: a current view entry is green" "$(run_guard "${A}")" \
	"7 in-repo entries"

stage_views "${A}"
python3 -c 'import sys; p = sys.argv[1]; t = open(p).read(); open(p, "w").write(t.replace("8a79c040e7a2a1d1f0c4b8a5e6d7c8b9a0f1e2d3", "bafd73847c3a0e3b1d2f4a5b6c7d8e9f0a1b2c3d"))' "${A}/${WF}"
expect_green "VIEWS: a pin bump elsewhere in the file leaves the view's digest where it was" \
	"$(run_guard "${A}")" "7 in-repo entries"

stage_views "${A}"
# The `if: !cancelled()` of the first collaboration step is removed.
# shellcheck disable=SC2016 # the `${{ }}` is the workflow's own syntax, not the shell's
python3 -c 'import sys; p = sys.argv[1]; t = open(p).read(); k = "collaboration ViewModel unit suites\n        if: ${{ !cancelled() }}\n"; assert t.count(k) == 1; open(p, "w").write(t.replace(k, "collaboration ViewModel unit suites\n"))' "${A}/${WF}"
expect_red "VIEWS: an edit inside the part the suite reads is NEW DRIFT on the view entry" \
	"$(run_guard "${A}")" \
	"NEW DRIFT" "control: ${C2}" "harness: ${H2}" "subject: ${WF}#${VIEW}"

stage_views "${A}"
printf '%s  %s#no-such-view\n' "${ZEROS}" "${WF}" >>"${A}/${C2}"
expect_red "VIEWS: an entry naming a view nobody defines digests as absent, not as the file" \
	"$(run_guard "${A}")" \
	"NEW DRIFT" "subject: ${WF}#no-such-view"

# --- PINS -------------------------------------------------------------------
# Step 6 relays the remedies of scripts/check-platform-lock-pins.sh, so it must
# relay each with the command that can fix it. `repro lock update` moves a pin
# a lock already has, on any host; it cannot add a dependency the native lock
# lacks, which only the arm64 darwin re-solve does. Here repro.lock pins dep-a
# and dep-b, and the native lock has dep-a at another revision and no dep-b.
PIN_A="a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1"
PIN_A0="a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0"
PIN_B="b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2"
RESOLVE="repro lock refresh . --lock locks/arm64-macosx.lock --platform=arm64-macosx"
# `pins_lock PATH PLATFORM NAME@REVISION...` — a solve file in the layout
# reprobuild writes: one `deps` record per line, the `self` record first.
pins_lock() {
	local path="$1" platform="$2" dep
	shift 2
	mkdir -p "$(dirname "${path}")"
	{
		printf 'schema = "reprobuild.solved-graph-lock.v3"\n\n[lock]\n'
		printf 'platform = "%s"\npackages = []\ndeps = [\n' "${platform}"
		printf '  { name = "fixture", self = "true", coord_kind = "vcs", revision = "%s" }' "${PIN_A0}"
		for dep in "$@"; do
			printf ',\n  { name = "%s", coord_kind = "vcs", revision = "%s" }' "${dep%@*}" "${dep#*@}"
		done
		printf '\n]\n'
	} >"${path}"
}

stage "${A}"
pins_lock "${A}/repro.lock" amd64-linux "dep-a@${PIN_A}" "dep-b@${PIN_B}"
pins_lock "${A}/locks/arm64-macosx.lock" arm64-macosx "dep-a@${PIN_A0}"
git -C "${A}" add -A
pins_out="$(run_guard "${A}")"
expect_red "PINS: a dependency the native lock lacks is relayed with the arm64 re-solve" \
	"${pins_out}" \
	"1 platform-lock pin drift" "repro.lock: dep-b ${PIN_B}" \
	"repro lock update dep:dep-a --to ${PIN_A}" \
	"only in repro.lock: dep-b ${PIN_B}" "${RESOLVE}"
if grep -qF "repro lock update dep:dep-b" <<<"${pins_out}"; then
	bad "PINS: dep-b is relayed with a 'repro lock update', which cannot add it"
else
	ok "PINS: no 'repro lock update' is relayed for the dependency the native lock lacks"
fi

# ...and a pin both locks have keeps its any-host move: a gate that sent every
# drift to a Mac would be red here.
stage "${A}"
pins_lock "${A}/repro.lock" amd64-linux "dep-a@${PIN_A}" "dep-b@${PIN_B}"
pins_lock "${A}/locks/arm64-macosx.lock" arm64-macosx "dep-a@${PIN_A0}" "dep-b@${PIN_B}"
git -C "${A}" add -A
pins_out="$(run_guard "${A}")"
expect_red "PINS: a moved pin is relayed with its any-host move" \
	"${pins_out}" \
	"1 platform-lock pin drift" "repro lock update dep:dep-a --to ${PIN_A}"
if grep -qF "only in " <<<"${pins_out}"; then
	bad "PINS: a pin both locks have is relayed as a dependency only one has"
else
	ok "PINS: a pin both locks have is not relayed as a dependency only one has"
fi

# --- NO WRITER --------------------------------------------------------------
# The ledger is edited by a person, deliberately, in the diff a reviewer reads.
# A red run must leave it byte-for-byte as it was, and there is no flag to make
# the gate write it.
stage "${A}"
printf '# edited\n' >>"${A}/src/a/subj1.nim"
before="$(sha "${A}/${LEDGER_REL}")"
run_guard "${A}" >/dev/null
if [ "$(sha "${A}/${LEDGER_REL}")" = "${before}" ]; then
	ok "NO WRITER: a red run leaves the ledger untouched"
else
	bad "NO WRITER: the gate modified the ledger"
fi
bash "${guard}" --root "${A}" --update-ledger >/dev/null 2>&1
rc=$?
if [ "${rc}" -eq 2 ] && [ "$(sha "${A}/${LEDGER_REL}")" = "${before}" ]; then
	ok "NO WRITER: an unknown flag (--update-ledger) is refused with exit 2"
else
	bad "NO WRITER: --update-ledger was not refused with exit 2 (rc=${rc})"
fi

echo
echo "${checks} check(s), ${failures} failure(s)"
if [ "${failures}" -gt 0 ]; then
	echo "RESULT: FAILED — every arm must be killed by the rule written for it"
	exit 1
fi
echo "RESULT: OK"
