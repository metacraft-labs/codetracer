#!/usr/bin/env bash
#
# reachability-ratchet-test.sh — does `--max` bite where it is supposed to?
#
# WHY THIS EXISTS
# ---------------
# `frontend-reachability-guard.py` had no contract suite at all. Its sibling
# `reachability-prose-guard-test.sh` tests the SENTENCES that describe the
# threshold; nothing tested the threshold. That gap is how the defect this file
# was written for survived in the open: `--max` was a `>` and not an `=`, the
# backlog fell from 1228 to 1223 when dead entry points were deleted, and the
# ceiling stayed at 1228 — five free slots, for five new unreached exports that
# could land without reddening `lint-nim`. `ci/lint/nim.sh` said so in its own
# header, in the present tense, for as long as it was true.
#
# It shipped as an EQUALITY on that rule — the shell-gate inventory's, almost
# word for word: slack under a ceiling is a budget. Since 2026-09-12 it is a
# CEILING again, and the slack side is a loud report rather than a failure; arm
# 2 below carries the measurement that decided it.
#
# WHY A SYNTHETIC TREE, AND WHY ITS COUNT IS ASSERTED FIRST
# ---------------------------------------------------------
# Every arm below is a claim about what the guard does at a KNOWN count. Against
# the real `src/frontend` the count is 1078 and moves whenever anyone exports a
# symbol, so an arm written against it would be measuring the tree rather than
# the ratchet — and would go red for reasons that have nothing to do with this
# file. The fixture is four unreached exports in two modules.
#
# THE NON-VACUITY CHECK IS THE FIRST ONE, and it is not a formality: if the
# fixture produced no findings, `--max 0` would pass, `--max 1` would report
# slack, and every arm below would still look like it was working. A suite whose
# subject is empty grades itself.
#
# ARM 5 IS NOT ABOUT THE RATCHET, AND HAS ITS OWN TREE (added 2026-10-22).
# It pins what the guard COUNTS on a declaration line, because the count the
# ratchet compares is only as good as that rule: skipping whole declaration
# lines put 89 false findings into the 1298 measured at `d46def9e3`. It uses a
# second synthetic tree so the four-finding fixture above, and the CONTROL that
# asserts its count, stay exactly what they were.
#
# Run: bash ci/test/reachability-ratchet-test.sh

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
guard="${repo_root}/ci/test/frontend-reachability-guard.py"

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

# Four exported declarations that no other module reads: `nobodyReachesMe`,
# `UnreadValue` and `alsoUnread` in `alpha`, and `betaEntry` in `beta`. The
# number is what matters, and it is asserted below rather than assumed.
#
# `reachedByBeta` is NOT one of them, and until 2026-10-22 this fixture said it
# was. The comment here read "`beta` ... calls one of them, which is
# deliberately NOT enough: `betaEntry` is itself unreached, so the guard counts
# all four." That is transitivity, which the guard does not implement (caveat 2
# in its header), and the four was only ever produced by the defect ARM 5 pins:
# `betaEntry`'s call sits on its own one-line declaration, and the guard skipped
# every identifier on a declaration line. With that corrected the call counts,
# as a cross-module call should, so `alsoUnread` was added to keep the count —
# and every arm's number — at four for a reason that is true.
mkdir -p "${work}/src/frontend"
cat >"${work}/src/frontend/alpha.nim" <<'NIM'
import beta

proc reachedByBeta*(): int = 1
proc nobodyReachesMe*(): int = 2
const UnreadValue* = 7
proc alsoUnread*(): int = 3
NIM
cat >"${work}/src/frontend/beta.nim" <<'NIM'
import alpha

proc betaEntry*(): int = reachedByBeta()
NIM

# THE FIXTURE'S OWN ALLOW-LIST, EMPTY. Without `--allowlist` the guard reads
# the repository's, whose entries name symbols this tree does not declare, so
# every one of them is reported STALE and every arm exits 2 for a reason that
# has nothing to do with the ratchet (it did, the day the list gained its first
# entries: 2026-10-22).
fixture_allowlist="${work}/empty-allowlist.txt"
: >"${fixture_allowlist}"

run_guard() { python3 "${guard}" --repo-root "${work}" --allowlist "${fixture_allowlist}" "$@" 2>&1; }

echo "=== reachability ratchet contract — nine arms ==="
echo

# ---------------------------------------------------------------------------
# NON-VACUITY. Assert the fixture's count before asserting anything about it.
# ---------------------------------------------------------------------------
base_out="$(run_guard)"
base_rc=$?
fixture_findings="$(printf '%s\n' "${base_out}" |
	grep -oE '^findings *: *[0-9]+' | grep -oE '[0-9]+' | head -1)"
if [ "${fixture_findings:-0}" -eq 4 ]; then
	ok "CONTROL: the fixture produces exactly 4 findings — the arms below have a subject"
else
	bad "CONTROL: the fixture produced ${fixture_findings:-<none>} findings, expected 4"
	printf '%s\n' "${base_out}" | head -8 | sed 's/^/           /'
	echo
	echo "${checks} check(s), ${failures} failure(s)"
	echo "RESULT: FAILED — with the wrong subject every arm below is vacuous"
	exit 1
fi

# And that a bare run still REPORTS rather than enforcing. This is the behaviour
# the ratchet is layered on top of; if it had changed, the arms would be testing
# a different instrument.
if [ "${base_rc}" -eq 0 ] &&
	grep -q 'Reported, not enforced' <<<"${base_out}"; then
	ok "CONTROL: with no --max and no --enforce the guard reports and exits 0"
else
	bad "CONTROL: a bare run did not report-and-exit-0 (rc=${base_rc})"
fi
echo

# ---------------------------------------------------------------------------
# ARM 1 — THE EXACT COUNT PASSES. Without this, arm 3 would be satisfied by a
# guard that simply always fails, and arm 2 by one that never does.
# ---------------------------------------------------------------------------
out="$(run_guard --max 4)"
rc=$?
if [ "${rc}" -eq 0 ] && ! grep -q 'RATCHET' <<<"${out}"; then
	ok "1/the exact count passes: --max 4 over 4 findings exits 0"
else
	bad "1/--max 4 over 4 findings did not pass (rc=${rc})"
	printf '%s\n' "${out}" | grep RATCHET | sed 's/^/           /'
fi

# ---------------------------------------------------------------------------
# ARM 2 — SLACK IS REPORTED AND IS NOT A FAILURE (changed 2026-09-12).
#
# This arm asserted the opposite until 2026-09-12, and the change is a decision
# rather than a relaxation, so the old assertion is quoted rather than deleted:
# it required `--max 5` over 4 findings to EXIT NON-ZERO, on the rule that slack
# under a ceiling is a budget.
#
# What the equality did in practice was measured instead of argued.
# `f274fa68` and `ab7ce4c1` (2026-09-05) carry 1225 findings against a ceiling
# of 1226 and both exit 1: CI was red for five hours because the tree had got
# BETTER, and went green again only when an unrelated commit put the count back
# up to 1226. A gate whose failure asks a developer to undo an improvement — or
# to edit a number in a different file — is the "guard that gets switched off"
# this instrument's own header is about.
#
# So the budget is answered by reporting it loudly rather than by failing on it.
# ARM 2b is what keeps that honest: the report must still name the value, so it
# is actionable rather than decorative. The permanent answer is "no new findings
# in files this change touched" and is recorded in the guard's header; it is a
# repo-wide policy change and is deliberately not implemented here.
# ---------------------------------------------------------------------------
out="$(run_guard --max 5)"
rc=$?
if [ "${rc}" -eq 0 ] && grep -q 'RATCHET SLACK' <<<"${out}"; then
	ok "2/a ceiling with slack under it REPORTS and does not fail: --max 5 over 4 findings exits 0"
else
	bad "2/--max 5 over 4 findings did not report-and-pass (rc=${rc}); a ceiling is not an equality"
	printf '%s\n' "${out}" | tail -4 | sed 's/^/           /'
fi

# And it must say which way to move, by number. "Lower it" without the value is
# the kind of message that gets the ceiling raised instead.
if grep -q 'Lower it to 4' <<<"${out}"; then
	ok "2b/the slack message names the number to lower it to"
else
	bad "2b/the slack message does not name the value (wanted 'Lower it to 4')"
fi

# ---------------------------------------------------------------------------
# ARM 3 — AND THE DIRECTION THAT MATTERS STILL BITES. A new unreached export
# must still redden the lane; relaxing the slack side in 2026-09-12 must not
# have traded one direction for the other, and this is the arm that says so.
# ---------------------------------------------------------------------------
out="$(run_guard --max 3)"
rc=$?
if [ "${rc}" -ne 0 ] && grep -q 'RATCHET: 4 findings exceeds' <<<"${out}"; then
	ok "3/one over the ceiling still FAILS: --max 3 over 4 findings exits ${rc}"
else
	bad "3/--max 3 over 4 findings did not fail for its own reason (rc=${rc})"
	printf '%s\n' "${out}" | tail -3 | sed 's/^/           /'
fi

# ---------------------------------------------------------------------------
# ARM 4 — `--enforce` IS STILL THE HARDER SETTING. It has never been set by any
# caller in this repository, which is worth knowing when reading its verdicts:
# nothing has ever exercised it in CI. This arm is the only thing that does.
# ---------------------------------------------------------------------------
out="$(run_guard --enforce)"
rc=$?
if [ "${rc}" -ne 0 ] && grep -q 'ENFORCE: 4 exported symbols' <<<"${out}"; then
	ok "4/--enforce fails on any finding at all: exits ${rc} over 4"
else
	bad "4/--enforce did not fail over 4 findings (rc=${rc})"
	printf '%s\n' "${out}" | tail -3 | sed 's/^/           /'
fi

# ---------------------------------------------------------------------------
# ARM 5 — A DECLARATION LINE STILL USES WHAT IT NAMES (added 2026-10-22).
#
# THE DEFECT. `mentions_in` skipped every identifier on a declaration line, so a
# symbol would not count as reaching itself. That also dropped everything else
# on the line: the types in a one-line signature, a const's initializer, a
# one-line routine's whole body. `CallRowPitch* = CallRowToggleEmRatio *
# float(CodeFontPx)` in `gpui/app/leaves.nim` therefore did not reach
# `gpui/chrome.CodeFontPx`, which it plainly reads. Measured at `d46def9e3` as
# a diff of two runs, one per rule: 89 false findings (64 types, 21 values, 4
# routines) — 13 now read from another module, 76 now in bucket C (read only
# on their own module's one-line declarations, not counted) — and the ratchet
# went red over them. The same signature wrapped
# over two lines DID count, because only the first line is a declaration line
# — so the answer depended on where a formatter broke the line.
#
# THE TREE. `alpha` exports `Seed` and `Frame`; `beta` reads each of them only
# on a ONE-LINE declaration of its own (`Derived`'s initializer, `make`'s
# return type) and nowhere else. Under the old rule `Seed` and `Frame` are
# findings; under the corrected one they are not. That is the check that
# FAILED against the unfixed guard (`git show d46def9e3:ci/test/
# frontend-reachability-guard.py`) and passes now.
#
# THE TWO CONTROLS, without which the arm could pass vacuously:
#   * POSITIVE: `loner` is exported and named by nothing. A guard that had
#     stopped reporting anything would pass the "Seed is not a finding" check,
#     so `loner` must still be one.
#   * SELF-REFERENCE: `selfOnly` names itself on its own declaration line and
#     nowhere else. The exclusion that was too wide must still exclude THAT,
#     or a symbol reaches itself. It must land in bucket "nothing" — if its own
#     line counted, it would be "own-module-only" instead, which is not counted
#     and would hide it.
# `Derived` and `make` are themselves unreached, so the counted total is
# exactly four, and that is asserted too.
# ---------------------------------------------------------------------------
decl_tree="${work}/decl-line"
mkdir -p "${decl_tree}/src/frontend"
cat >"${decl_tree}/src/frontend/alpha.nim" <<'NIM'
const Seed* = 1
type Frame* = object
proc loner*(): int = 3
proc selfOnly*(n: int): int = (if n <= 0: 0 else: selfOnly(n - 1))
NIM
cat >"${decl_tree}/src/frontend/beta.nim" <<'NIM'
import alpha

const Derived* = Seed + 1
proc make*(): Frame = discard
NIM

decl_json="${work}/decl-line.json"
decl_out="$(python3 "${guard}" --repo-root "${decl_tree}" \
	--allowlist "${fixture_allowlist}" --json "${decl_json}" 2>&1)"
decl_rc=$?
# `name:bucket` per counted finding, sorted: the guard's own JSON, not its prose.
decl_findings="$(python3 -c '
import json, sys
data = json.load(open(sys.argv[1]))
print(" ".join(sorted(f["name"] + ":" + f["bucket"] for f in data["findings"])))
' "${decl_json}" 2>&1)"

if [ "${decl_rc}" -eq 0 ] && [ -n "${decl_findings}" ]; then
	ok "5/CONTROL: the declaration-line tree ran and produced findings (${decl_findings})"
else
	bad "5/CONTROL: the declaration-line tree did not run cleanly (rc=${decl_rc})"
	printf '%s\n' "${decl_out}" | head -8 | sed 's/^/           /'
fi

case " ${decl_findings} " in
*" Seed:"* | *" Frame:"*)
	bad "5a/an export read only on another module's ONE-LINE declaration is reported as unreached (${decl_findings})"
	;;
*)
	ok "5a/a const initializer and a one-line return type reach what they name: Seed and Frame are not findings"
	;;
esac

case " ${decl_findings} " in
*" loner:nothing "*)
	ok "5b/POSITIVE CONTROL: an export nothing names is still a finding"
	;;
*)
	bad "5b/POSITIVE CONTROL: \`loner\` is not reported in bucket nothing (${decl_findings})"
	;;
esac

case " ${decl_findings} " in
*" selfOnly:nothing "*)
	ok "5c/a name on its own declaration line does not reach itself"
	;;
*)
	bad "5c/\`selfOnly\` is not in bucket nothing, so its own declaration line counted as a reader (${decl_findings})"
	;;
esac

if [ "${decl_findings}" = "Derived:nothing loner:nothing make:nothing selfOnly:nothing" ]; then
	ok "5d/the tree's counted findings are exactly Derived, loner, make and selfOnly"
else
	bad "5d/counted findings were '${decl_findings}', expected 'Derived:nothing loner:nothing make:nothing selfOnly:nothing'"
fi

# ---------------------------------------------------------------------------
# ARM 6 — READERS THAT ARE NOT IDENTIFIERS (added 2026-12-09).
#
# THE DEFECT. `mentions_in` counted identifiers and nothing else, so three
# kinds of export could never be reached: an operator (`a == b` never spells
# `==` as a name), a setter (`x.level = 3` names `level`, not `level=`), and an
# IPC handler that `indexIpcHandlers` / `uiIpcHandlers` builds from a message
# string. At `7a4c75982` that was 150 operators and 18 setters in bucket
# "nothing" by construction, plus 137 handlers whose registration string sits
# in `ipc_utils.configureIpcMain` or `ui_js.configureIPC`.
#
# THE TREE. `alpha` declares one of each, and `beta` reaches each the way the
# product does: `==` through `!=`, `<` through `>`, `level=` by assignment,
# `onLoadThing` by the string "load-thing" in an `indexIpcHandlers` block.
# Against the guard before this change all four are findings; that is the
# check that failed, and it passes now.
#
# THE CONTROLS: `$` is declared and used nowhere (an operator nobody calls
# must still be reported), and `onNeverSent` has no string in any block (the
# rule reads the registration, it does not assume one). The string "orphan" in
# `beta` sits OUTSIDE the block and must not reach `onOrphan`.
# ---------------------------------------------------------------------------
op_tree="${work}/non-identifier"
mkdir -p "${op_tree}/src/frontend"
cat >"${op_tree}/src/frontend/alpha.nim" <<'NIM'
type Thing* = object
  x: int
proc `==`*(a, b: Thing): bool = a.x == b.x
proc `<`*(a, b: Thing): bool = a.x < b.x
proc `$`*(a: Thing): string = "thing"
proc `level=`*(a: var Thing, v: int) = a.x = v
proc onLoadThing*(sender: int, response: int) = discard
proc onNeverSent*(sender: int, response: int) = discard
proc onOrphan*(sender: int, response: int) = discard
NIM
cat >"${op_tree}/src/frontend/beta.nim" <<'NIM'
import alpha

proc compare*(a, b: Thing): bool =
  if a != b: return a > b
  false

proc reset*(t: var Thing) =
  t.level = 0

proc configure*() =
  indexIpcHandlers("CODETRACER::"):
    # the one message this tree registers
    "load-thing"
  let unrelated = "orphan"
NIM

op_json="${work}/non-identifier.json"
op_out="$(python3 "${guard}" --repo-root "${op_tree}" \
	--allowlist "${fixture_allowlist}" --json "${op_json}" 2>&1)"
op_rc=$?
op_findings="$(python3 -c '
import json, sys
data = json.load(open(sys.argv[1]))
print(" ".join(sorted(f["name"] + ":" + f["bucket"] for f in data["findings"])))
' "${op_json}" 2>&1)"

if [ "${op_rc}" -eq 0 ] && [ -n "${op_findings}" ]; then
	ok "6/CONTROL: the non-identifier tree ran and produced findings (${op_findings})"
else
	bad "6/CONTROL: the non-identifier tree did not run cleanly (rc=${op_rc})"
	printf '%s\n' "${op_out}" | head -8 | sed 's/^/           /'
fi

case " ${op_findings} " in
*" ==:"* | *" <:"* | *" level=:"* | *" onLoadThing:"*)
	bad "6a/an operator, a setter or a string-registered IPC handler with a reader is reported (${op_findings})"
	;;
*)
	ok "6a/!= reaches ==, > reaches <, 't.level = 0' reaches level=, 'load-thing' reaches onLoadThing"
	;;
esac

for control in '$' onNeverSent onOrphan; do
	case " ${op_findings} " in
	*" ${control}:nothing "*)
		ok "6b/POSITIVE CONTROL: ${control} (no reader of any kind) is still a finding"
		;;
	*)
		bad "6b/POSITIVE CONTROL: ${control} is not in bucket nothing (${op_findings})"
		;;
	esac
done

if [ "${op_findings}" = '$:nothing compare:nothing configure:nothing onNeverSent:nothing onOrphan:nothing reset:nothing' ]; then
	ok "6c/the tree's counted findings are exactly \$, compare, configure, onNeverSent, onOrphan and reset"
else
	bad "6c/counted findings were '${op_findings}'"
fi

# ---------------------------------------------------------------------------
# ARM 7 — THE READERS THE GUARD MISSED (2026-12-31). Two calls the guard did
# not see, each planted once:
#   7a  a PRODUCT module named like a test (`feature/test_results_menu.nim`,
#       imported by `app.nim`) calls `usedByResultsMenu`; the name rule alone
#       took it for a test, so the call counted as tested-only;
#   7b  a module OUTSIDE src/frontend that imports a frontend module
#       (`src/plugin_sdk/sdk.nim`) calls `usedBySdk`; the scan stopped at
#       src/frontend, so the call counted as nothing.
# And the controls that keep the repair from going too far: a test-named file
# no product module imports is still a test (`testedOnly` stays tested-only),
# and a module outside src/frontend that imports none of it is no reader
# (`readOnlyByOutsider` stays nothing).
# ---------------------------------------------------------------------------
rd_tree="${work}/readers"
mkdir -p "${rd_tree}/src/frontend/feature" "${rd_tree}/src/plugin_sdk" "${rd_tree}/src/other"
cat >"${rd_tree}/src/frontend/core.nim" <<'NIM'
proc usedByResultsMenu*(): int = 1
proc usedBySdk*(): int = 2
proc testedOnly*(): int = 3
proc readOnlyByOutsider*(): int = 4
proc usedThroughChain*(): int = 5
proc usedBySpacedImport*(): int = 6
proc declaredByOutsider*(): int = 7
proc usedByFromImport*(): int = 8
NIM
cat >"${rd_tree}/src/frontend/app.nim" <<'NIM'
import feature/test_results_menu
import feature / [ test_chain_head ]
discard menuEntry()
discard chainHead()
NIM
# 7d: the fixpoint. test_chain_head is imported by app.nim (spaced bracket
# form, 7e), and imports test_chain_a_tail, which only it imports and which
# sorts first, so one pass over the files in order does not reach it.
cat >"${rd_tree}/src/frontend/feature/test_chain_head.nim" <<'NIM'
import ./test_chain_a_tail
proc chainHead*(): int = chainTail()
NIM
cat >"${rd_tree}/src/frontend/feature/test_chain_a_tail.nim" <<'NIM'
import ../ core
proc chainTail*(): int = usedThroughChain()
NIM
cat >"${rd_tree}/src/frontend/feature/test_results_menu.nim" <<'NIM'
import ../core
proc menuEntry*(): int = usedByResultsMenu()
NIM
cat >"${rd_tree}/src/frontend/feature/test_core_suite.nim" <<'NIM'
import ../core
doAssert testedOnly() == 3
NIM
cat >"${rd_tree}/src/plugin_sdk/sdk.nim" <<'NIM'
import ../frontend/core
proc sdkCall*(): int = usedBySdk()
NIM
# 7e: an outside reader whose only import is spelled `a / [ b ]`.
cat >"${rd_tree}/src/plugin_sdk/spaced.nim" <<'NIM'
import ../ frontend / [ core ]
proc spacedCall*(): int = usedBySpacedImport()
NIM
# 7g: an outside reader whose import is `from x import y`.
cat >"${rd_tree}/src/plugin_sdk/fromimp.nim" <<'NIM'
from ../frontend/core import usedByFromImport
proc fromCall*(): int = usedByFromImport()
NIM
# 7f: an outside reader DECLARING a name the frontend exports, and not
# calling it: its declaration line is no use of the frontend's.
cat >"${rd_tree}/src/plugin_sdk/shadow.nim" <<'NIM'
import ../frontend/core
proc declaredByOutsider*(): int = 70
NIM
cat >"${rd_tree}/src/other/tool.nim" <<'NIM'
proc tool*(): int = readOnlyByOutsider
NIM
rd_json="${work}/readers.json"
rd_out="$(python3 "${guard}" --repo-root "${rd_tree}" \
	--allowlist "${fixture_allowlist}" --json "${rd_json}" 2>&1)"
rd_rc=$?
rd_findings="$(python3 -c '
import json, sys
data = json.load(open(sys.argv[1]))
print(" ".join(sorted(f["name"] + ":" + f["bucket"] for f in data["findings"])))
' "${rd_json}" 2>&1)"
if [ "${rd_rc}" -eq 0 ] && [ -n "${rd_findings}" ]; then
	ok "7/CONTROL: the readers tree ran and produced findings (${rd_findings})"
else
	bad "7/CONTROL: the readers tree did not run cleanly (rc=${rd_rc})"
	printf '%s\n' "${rd_out}" | head -8 | sed 's/^/           /'
fi
case " ${rd_findings} " in
*" usedByResultsMenu:"*) bad "7a/a product module named like a test is not read as a reader (${rd_findings})" ;;
*) ok "7a/test_results_menu.nim, imported by a product module, reaches usedByResultsMenu" ;;
esac
case " ${rd_findings} " in
*" usedBySdk:"*) bad "7b/a module outside src/frontend that imports it is not read as a reader (${rd_findings})" ;;
*) ok "7b/src/plugin_sdk/sdk.nim, importing a frontend module, reaches usedBySdk" ;;
esac
case " ${rd_findings} " in
*" usedThroughChain:"*) bad "7d/a product module imported only by a test-named product module is not read (${rd_findings})" ;;
*) ok "7d/test_chain_a_tail.nim, imported only through test_chain_head.nim, reaches usedThroughChain" ;;
esac
case " ${rd_findings} " in
*" usedBySpacedImport:"*) bad "7e/an import spelled 'a / [ b ]' is not resolved (${rd_findings})" ;;
*) ok "7e/spaced.nim's 'import ../ frontend / [ core ]' reaches usedBySpacedImport" ;;
esac
case " ${rd_findings} " in
*" usedByFromImport:"*) bad "7g/an import spelled 'from x import y' is not resolved (${rd_findings})" ;;
*) ok "7g/fromimp.nim's 'from ../frontend/core import' reaches usedByFromImport" ;;
esac
if [ "${rd_findings}" = 'declaredByOutsider:nothing readOnlyByOutsider:nothing testedOnly:tested-only' ]; then
	ok "7c/CONTROLS: the findings are exactly declaredByOutsider and readOnlyByOutsider (nothing) and testedOnly (tested-only)"
else
	bad "7c/counted findings were '${rd_findings}'"
fi

echo
echo "${checks} check(s), ${failures} failure(s)"
if [ "${failures}" -gt 0 ]; then
	echo "RESULT: FAILED"
	exit 1
fi
echo "  The ratchet passes at its number and BELOW it, fails above it, and names"
echo "  the value to lower the ceiling to when the tree has got better. And the"
echo "  count it compares reads a declaration line's uses, not only its name,"
echo "  and an operator, a setter or a string-registered IPC handler's reader."
echo "RESULT: OK"
